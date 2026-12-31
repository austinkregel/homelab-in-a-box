defmodule Homelab.Services.ReconcilerSwarmIngressTest do
  @moduledoc """
  The reconciler's ingress invariant on Docker Swarm.

  Swarm stores a service's networks by ID. The invariant's publish compared them with
  the network's name, never matched, and posted an update on every pass for every
  routed running deployment: each pass replaced the app's task (stopping the running
  one first) and added the network once more. On docker 27.5.1 a publish of an attached
  service left `Networks` as `[primary, ingress, ingress]` and a new task running.

  The invariant also must not post an update for a deployment whose release is
  replacing its workload: on Swarm that update replaces the release's own, and Swarm
  keeps the spec it replaced as the one to roll back to.
  """

  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments.Releases
  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.Repo
  alias Homelab.Services.Reconciler
  alias Homelab.SwarmDouble

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)

    # The reconciler runs in its own process, so the orchestrator and the Docker client are
    # the app's for these tests; they are put back after.
    orchestrator = Application.fetch_env!(:homelab, :orchestrator)
    docker_client = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :orchestrator, DockerSwarm)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 1)

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, orchestrator)
      Application.put_env(:homelab, :docker_client, docker_client)
      Application.delete_env(:homelab, :await_health_interval_ms)
      Application.delete_env(:homelab, :reconciler)
    end)

    tenant = insert(:tenant, slug: "acme")
    template = insert(:app_template, slug: "blog")
    %{tenant: tenant, template: template}
  end

  defp routed(ctx, attrs) do
    insert(
      :deployment,
      Keyword.merge(
        [tenant: ctx.tenant, app_template: ctx.template, domain: "blog.acme.test"],
        attrs
      )
    )
  end

  defp sync! do
    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now(10_000)
  end

  # The service `svc1` of the deployment `id`, attached to its route network and to its
  # space's, and one task.
  defp swarm(%{id: id}, task_state \\ "running") do
    route_network = "homelab_route_#{id}"

    SwarmDouble.start(
      service: %{
        "ID" => "svc1",
        "Version" => %{"Index" => 9},
        "Spec" => %{
          "Name" => "blog",
          "Labels" => %{"homelab.managed" => "true", "traefik.swarm.network" => route_network},
          "TaskTemplate" => %{
            "ContainerSpec" => %{"Image" => "blog:1"},
            "Networks" => [%{"Target" => "acme-net-id"}, %{"Target" => "route-id"}]
          }
        }
      },
      tasks: [SwarmDouble.task("t1", task_state, "running", "2026-12-17T20:00:00Z")],
      networks: %{route_network => "route-id"}
    )
  end

  defp networks(posted), do: get_in(posted, ["TaskTemplate", "Networks"])

  describe "a routed Swarm app" do
    test "is not updated on a pass when nothing changed", ctx do
      # Running long enough to count as stable: readiness does not hang on the health
      # Swarm reports, so the pass reaches the publish either way.
      Application.put_env(:homelab, :reconciler, stable_ms: 0)
      dep = routed(ctx, status: :running, external_id: "svc1")
      swarm = swarm(dep)

      sync!()
      :ok = Reconciler.sync_now(10_000)

      # Neither pass took the service off its route network or added it again.
      assert Repo.reload!(dep).status == :running
      assert SwarmDouble.posted(swarm) == []
    end

    # Granting its route again is a service update, which replaces the task that came up.
    test "is not reported up again by the reconciler once it was reported down", ctx do
      Application.put_env(:homelab, :reconciler, stable_ms: 0)
      dep = routed(ctx, status: :failed, external_id: "svc1")
      swarm(dep)

      sync!()

      assert Repo.reload!(dep).status == :failed
    end
  end

  describe "a deployment a release holds" do
    # Mid-deploy on Swarm: the update stopped the old task, the listener marked the row
    # stopped, and the release still holds it.
    test "is left to the release by the ingress invariant", ctx do
      dep = routed(ctx, status: :stopped, external_id: "svc1")
      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
      {:ok, _} = Releases.acquire_lease(release, "release-owner", 120)
      swarm = swarm(dep)

      sync!()

      assert SwarmDouble.posted(swarm) == []
    end

    test "is cut again once no release holds it", ctx do
      dep = routed(ctx, status: :stopped, external_id: "svc1")
      swarm = swarm(dep)

      sync!()

      assert [posted | _] = SwarmDouble.posted(swarm)
      assert networks(posted) == [%{"Target" => "acme-net-id"}]
    end
  end
end
