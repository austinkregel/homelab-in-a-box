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
  alias Homelab.Services.Reconciler
  alias Homelab.SwarmDouble

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)
    on_exit(fn -> Application.delete_env(:homelab, :reconciler) end)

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

  describe "a routed Swarm app" do
    # The reconciler runs in its own process, so the Docker client is the app's for
    # this test; it is put back after.
    setup do
      previous = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      Application.put_env(:homelab, :await_health_interval_ms, 1)

      on_exit(fn ->
        Application.put_env(:homelab, :docker_client, previous)
        Application.delete_env(:homelab, :await_health_interval_ms)
      end)

      test_pid = self()

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, &DockerSwarm.list_services/0)
      |> stub(:publish, fn id, network ->
        send(test_pid, {:published, id})
        DockerSwarm.publish(id, network)
      end)
      |> stub(:unpublish, fn id, network ->
        send(test_pid, {:unpublished, id})
        DockerSwarm.unpublish(id, network)
      end)

      :ok
    end

    test "is not updated on a pass when nothing changed", ctx do
      # Running long enough to count as stable: readiness does not hang on the health
      # Swarm reports, so the pass reaches the publish either way.
      Application.put_env(:homelab, :reconciler, stable_ms: 0)
      routed(ctx, status: :running, external_id: "svc1")

      swarm =
        SwarmDouble.start(
          service: %{
            "ID" => "svc1",
            "Version" => %{"Index" => 9},
            "Spec" => %{
              "Name" => "blog",
              "Labels" => %{"homelab.managed" => "true"},
              "TaskTemplate" => %{
                "ContainerSpec" => %{"Image" => "blog:1"},
                "Networks" => [%{"Target" => "acme-net-id"}, %{"Target" => "ingress-id"}]
              }
            }
          },
          tasks: [SwarmDouble.task("t1", "running", "running", "2026-12-17T20:00:00Z")],
          networks: %{Homelab.Infrastructure.internal_network() => "ingress-id"}
        )

      sync!()
      :ok = Reconciler.sync_now(10_000)

      # Both passes held the route up, and neither changed the service.
      assert_received {:published, "svc1"}
      assert_received {:published, "svc1"}
      refute_received {:unpublished, "svc1"}
      assert SwarmDouble.posted(swarm) == []
    end
  end

  describe "a deployment a release holds" do
    setup do
      test_pid = self()

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, []} end)
      |> stub(:publish, fn id, _network ->
        send(test_pid, {:published, id})
        :ok
      end)
      |> stub(:unpublish, fn id, _network ->
        send(test_pid, {:unpublished, id})
        :ok
      end)

      :ok
    end

    # Mid-deploy on Swarm: the update stopped the old task, the listener marked the row
    # stopped, and the release still holds it.
    test "is left to the release by the ingress invariant", ctx do
      dep = routed(ctx, status: :stopped, external_id: "svc1")
      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
      {:ok, _} = Releases.acquire_lease(release, "release-owner", 120)

      sync!()

      refute_received {:unpublished, "svc1"}
      refute_received {:published, "svc1"}
    end

    test "is cut again once no release holds it", ctx do
      routed(ctx, status: :stopped, external_id: "svc1")

      sync!()

      assert_received {:unpublished, "svc1"}
    end
  end
end
