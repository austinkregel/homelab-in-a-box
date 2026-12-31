defmodule Homelab.Deployments.StrandedGuardTest do
  @moduledoc """
  A deployment stranded on a Swarm service (the orchestrator moved to Engine while its
  Swarm service still runs its task) is moved only by a Reclaim release, whose
  `:remove_swarm_service` step removes the service before the container is deployed.

  Every other release would deploy an Engine container beside the Swarm task: the Engine
  driver names its container `homelab_<tenant>_<app>` while the task is
  `homelab_<tenant>_<app>.1.<task-id>`, so nothing replaces one with the other and both
  mount the same named volumes. So a config save, a Start, a Recreate and a Redeploy of a
  stranded deployment, or a release that would deploy one as a companion, are refused
  before anything is planned.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{Reclaim, Release, ReleaseRunner, Releases}
  alias Homelab.Docker.PlainEngineClient

  setup :set_mox_global
  setup :verify_on_exit!

  @service_id "g80c1na7x6snxs3j1p5qeqdr2"
  @task_id "15135c2e831a"

  setup do
    insert(:user, role: :admin)

    previous =
      for key <- [:docker_client, :ingress_proxy_ensurer, :await_health_interval_ms],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:homelab, key, v)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    test_pid = self()

    # The Swarm service and its task container, both still running.
    {:ok, swarm} = Agent.start_link(fn -> %{service: true, tasks: [@task_id]} end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts ->
        if Agent.get(swarm, & &1.service),
          do: {:ok, [%{"ID" => @service_id, "Spec" => %{"Name" => "homelab_home_redis"}}]},
          else: {:ok, []}

      # The tasks carry this service's id; nothing else is a Swarm task.
      "/containers/json?all=true&filters=" <> filters, _opts ->
        if URI.decode(filters) =~ @service_id,
          do: {:ok, Enum.map(Agent.get(swarm, & &1.tasks), &task_container/1)},
          else: {:ok, []}

      # The app's route network, and no Traefik.
      path, opts ->
        PlainEngineClient.get(path, opts)
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> id, _opts ->
      send(test_pid, {:event, :service_removed, id})
      Agent.update(swarm, &%{&1 | service: false, tasks: []})
      {:ok, %{}}
    end)

    Homelab.Mocks.Orchestrator
    |> stub(:pull, fn spec ->
      send(test_pid, {:event, :pulled, spec.image})
      {:ok, "sha256:" <> spec.image}
    end)
    |> stub(:deploy, fn spec ->
      send(test_pid, {:event, :deployed, spec.service_name, Agent.get(swarm, & &1.tasks)})
      {:ok, "engine-" <> spec.service_name}
    end)
    |> stub(:get_service, fn id ->
      {:ok, %{id: id, state: :running, health: :healthy, labels: %{}}}
    end)
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:publish, fn _id, _network -> :ok end)
    |> stub(:unpublish, fn _id, _network -> :ok end)

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)
    |> stub(:delete_record, fn _zone, _id -> :ok end)

    tenant = insert(:tenant, slug: "home")

    deployment =
      insert(:deployment,
        tenant: tenant,
        app_template: insert(:app_template, slug: "redis", name: "Redis"),
        external_id: @service_id,
        status: :failed
      )

    %{deployment: deployment, tenant: tenant, swarm: swarm}
  end

  defp task_container(id) do
    %{"Id" => id, "Labels" => %{"com.docker.swarm.service.id" => @service_id}}
  end

  # Calls `plan` and, when it planned a release, runs it the way the release queue would,
  # so a release that should not have been planned shows what it would have deployed.
  defp plan_and_run(plan) do
    result = plan.()

    case result do
      {:ok, %Release{} = release} -> ReleaseRunner.run(release.id, owner: "stranded-test")
      _not_planned -> :ok
    end

    result
  end

  defp events do
    receive do
      {:event, _, _} = event -> [Tuple.delete_at(event, 0) | events()]
      {:event, _, _, _} = event -> [Tuple.delete_at(event, 0) | events()]
    after
      0 -> []
    end
  end

  defp reload(deployment), do: Deployments.get_deployment!(deployment.id)

  defp running_donor(tenant) do
    insert(:deployment,
      tenant: tenant,
      app_template: insert(:app_template, slug: "gluetun", name: "Gluetun"),
      external_id: "donor-container",
      status: :running
    )
  end

  # A new child whose donor already has a container, so deploying it plans the donor's
  # whole stack (`plan_stack_with_member/2`).
  defp joining_child(tenant, donor) do
    insert(:deployment,
      tenant: tenant,
      app_template: insert(:app_template, slug: "web", name: "Web"),
      network_parent_id: donor.id
    )
  end

  # Refused with the stranded deployment and its service, nothing planned or deployed,
  # the Swarm service left alone and the row still naming it.
  defp assert_refused(result, deployment) do
    assert result == {:error, {:stranded_on_swarm, deployment.id, @service_id}}
    assert events() == []
    assert Releases.get_active_release(deployment.id) == nil
    assert reload(deployment).external_id == @service_id
    assert {:ok, [%{service_id: @service_id}]} = Reclaim.stranded()
  end

  describe "a stranded deployment" do
    test "a config save is refused", ctx do
      result = plan_and_run(fn -> Deployments.reconverge_release(reload(ctx.deployment)) end)
      assert_refused(result, ctx.deployment)
    end

    test "a Start is refused", ctx do
      result = plan_and_run(fn -> Deployments.start_deployment(reload(ctx.deployment)) end)
      assert_refused(result, ctx.deployment)
    end

    test "a Recreate is refused", ctx do
      result = plan_and_run(fn -> Deployments.recreate_deployment(reload(ctx.deployment)) end)
      assert_refused(result, ctx.deployment)
    end

    test "a Redeploy with no release on record is refused", ctx do
      result = plan_and_run(fn -> Deployments.redeploy(reload(ctx.deployment)) end)
      assert_refused(result, ctx.deployment)
    end

    # The release on record is the failed Reclaim, and a Redeploy replays it as an
    # ordinary deploy, with no step that removes the service.
    test "a Redeploy after a Reclaim whose pull failed is refused", ctx do
      stub(Homelab.Mocks.Orchestrator, :pull, fn _spec -> {:error, :registry_down} end)

      assert {:ok, reclaim} = plan_and_run(fn -> Reclaim.reclaim(reload(ctx.deployment)) end)
      assert Releases.get_release(reclaim.id).status == :rolled_back
      assert events() == []

      test_pid = self()

      stub(Homelab.Mocks.Orchestrator, :pull, fn spec ->
        send(test_pid, {:event, :pulled, spec.image})
        {:ok, "sha256:" <> spec.image}
      end)

      result = plan_and_run(fn -> Deployments.redeploy(reload(ctx.deployment)) end)
      assert_refused(result, ctx.deployment)
    end

    test "a release that would deploy it as a companion is refused", ctx do
      app =
        insert(:deployment,
          tenant: ctx.tenant,
          app_template: insert(:app_template, slug: "web", name: "Web")
        )

      result = plan_and_run(fn -> Deployments.deploy_release(app, [reload(ctx.deployment)]) end)
      assert_refused(result, ctx.deployment)
      assert Releases.get_active_release(app.id) == nil
    end

    test "a netns stack it is a child of is refused", ctx do
      donor =
        insert(:deployment,
          tenant: ctx.tenant,
          app_template: insert(:app_template, slug: "gluetun", name: "Gluetun"),
          external_id: "donor-container",
          status: :running
        )

      ctx.deployment
      |> Ecto.Changeset.change(network_parent_id: donor.id)
      |> Homelab.Repo.update!()

      result = Deployments.redeploy_netns_stack(donor)
      assert_refused(result, ctx.deployment)
      assert Releases.get_active_release(donor.id) == nil
    end

    test "a new child joining it as a running netns donor is refused", ctx do
      child = joining_child(ctx.tenant, ctx.deployment)

      result = plan_and_run(fn -> Deployments.deploy_release(child) end)
      assert_refused(result, ctx.deployment)
      assert Releases.get_active_release(child.id) == nil
    end

    test "joining a running netns donor is refused when the child is the stranded one", ctx do
      donor = running_donor(ctx.tenant)

      ctx.deployment
      |> Ecto.Changeset.change(network_parent_id: donor.id)
      |> Homelab.Repo.update!()

      result = plan_and_run(fn -> Deployments.deploy_release(reload(ctx.deployment)) end)
      assert_refused(result, ctx.deployment)
      assert Releases.get_active_release(donor.id) == nil
    end

    test "the Reclaim release itself is planned and moves it", ctx do
      assert {:ok, release} = plan_and_run(fn -> Reclaim.reclaim(reload(ctx.deployment)) end)

      assert [{:pulled, _}, {:service_removed, @service_id}, {:deployed, _, []}] = events()
      assert Releases.get_release(release.id).status == :running
      assert Reclaim.stranded() == {:ok, []}
    end

    # Once it is no longer stranded, the same Start goes through as usual.
    test "after a Reclaim, a Start is planned", ctx do
      assert {:ok, _} = plan_and_run(fn -> Reclaim.reclaim(reload(ctx.deployment)) end)
      _ = events()

      assert {:ok, %Release{}} =
               plan_and_run(fn -> Deployments.start_deployment(reload(ctx.deployment)) end)

      assert [{:pulled, _}, {:deployed, _, []}] = events()
    end
  end

  describe "the stranded check" do
    test "a daemon that cannot list its services refuses the plan, saying why", ctx do
      stub(Homelab.Mocks.DockerClient, :get, fn "/services", _opts ->
        {:error, {:http_error, 500, %{"message" => "daemon on fire"}}}
      end)

      assert Deployments.start_deployment(reload(ctx.deployment)) ==
               {:error,
                {:swarm_check_failed, {:http_error, 500, %{"message" => "daemon on fire"}}}}

      assert Releases.get_active_release(ctx.deployment.id) == nil
    end

    test "a daemon that cannot be asked refuses a child joining a running donor", ctx do
      donor = running_donor(ctx.tenant)
      child = joining_child(ctx.tenant, donor)

      stub(Homelab.Mocks.DockerClient, :get, fn "/services", _opts ->
        {:error, {:http_error, 500, %{"message" => "daemon on fire"}}}
      end)

      assert Deployments.deploy_release(child) ==
               {:error,
                {:swarm_check_failed, {:http_error, 500, %{"message" => "daemon on fire"}}}}

      assert events() == []
      assert Releases.get_active_release(donor.id) == nil
      assert Releases.get_active_release(child.id) == nil
    end

    test "a child joining a running donor in a stack that is not stranded plans the stack",
         ctx do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts -> {:ok, []}
        "/containers/json?all=true&filters=" <> _rest, _opts -> {:ok, []}
      end)

      donor = running_donor(ctx.tenant)
      child = joining_child(ctx.tenant, donor)

      assert {:ok, %Release{} = release} = Deployments.deploy_release(child)
      assert release.deployment_id == donor.id
      assert Releases.get_active_release(donor.id).id == release.id
    end

    test "a daemon that cannot list task containers refuses the plan, saying why", ctx do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts -> {:ok, []}
        "/containers/json?all=true&filters=" <> _rest, _opts -> {:error, :timeout}
      end)

      assert Deployments.start_deployment(reload(ctx.deployment)) ==
               {:error, {:swarm_check_failed, :timeout}}

      assert Releases.get_active_release(ctx.deployment.id) == nil
    end

    # The service is gone, so only its task containers could say it is stranded, and the
    # daemon did not answer: unknown, not "not stranded".
    test "a daemon that cannot list task containers is an error on the stranded list" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts -> {:ok, []}
        "/containers/json?all=true&filters=" <> _rest, _opts -> {:error, :timeout}
      end)

      assert Reclaim.stranded() == {:error, :timeout}
    end

    # `GET /services` answers 503 on a daemon that is not part of a swarm, and a deployment
    # cannot be stranded on a swarm that does not exist.
    test "a plain Engine daemon plans as usual", ctx do
      stub(Homelab.Mocks.DockerClient, :get, &PlainEngineClient.get/2)

      assert {:ok, %Release{}} =
               plan_and_run(fn -> Deployments.start_deployment(reload(ctx.deployment)) end)

      assert [{:pulled, _}, {:deployed, _, [@task_id]}] = events()
    end

    test "with Swarm the active orchestrator nothing is stranded and the daemon is not asked",
         ctx do
      Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerSwarm)
      on_exit(fn -> Application.put_env(:homelab, :orchestrator, Homelab.Mocks.Orchestrator) end)

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        flunk("the daemon was asked #{path}")
      end)

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        flunk("the daemon was asked to delete #{path}")
      end)

      assert {:ok, %Release{}} = Deployments.reconverge_release(reload(ctx.deployment))
    end

    test "a deployment with no workload recorded does not ask the daemon", ctx do
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        flunk("the daemon was asked #{path}")
      end)

      fresh =
        insert(:deployment,
          tenant: ctx.tenant,
          app_template: insert(:app_template, slug: "fresh", name: "Fresh")
        )

      assert {:ok, %Release{}} = Deployments.deploy_release(fresh)
    end
  end
end
