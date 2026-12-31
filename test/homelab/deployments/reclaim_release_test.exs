defmodule Homelab.Deployments.ReclaimReleaseTest do
  @moduledoc """
  A Reclaim run end to end: `Reclaim.reclaim/1` and the release it plans, driven the way
  the release queue drives it.

  The image is pulled onto the Engine host before the Swarm service is removed, so a pull
  that fails leaves the service running. The release holds the deployment from the pull
  through the deploy, so nothing else is planned or run for it while its Swarm task is
  still alive.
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
  @registry_down {:http_error, 503, %{"message" => "registry unavailable"}}

  setup do
    insert(:user, role: :admin)

    previous =
      for key <- [
            :docker_client,
            :ingress_proxy_ensurer,
            :await_health_interval_ms,
            :reclaim_task_interval_ms,
            :reclaim_task_timeout_ms
          ],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    Application.put_env(:homelab, :reclaim_task_interval_ms, 1)
    Application.put_env(:homelab, :reclaim_task_timeout_ms, 50)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:homelab, key, v)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    test_pid = self()

    # The Swarm service and its one task container, which goes once the service is removed.
    {:ok, swarm} = Agent.start_link(fn -> %{service: true, tasks: ["15135c2e831a"]} end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts ->
        if Agent.get(swarm, & &1.service),
          do: {:ok, [%{"ID" => @service_id, "Spec" => %{"Name" => "homelab_home_redis"}}]},
          else: {:ok, []}

      "/containers/json?all=true&filters=" <> _rest, _opts ->
        {:ok, Enum.map(Agent.get(swarm, & &1.tasks), &%{"Id" => &1})}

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
      send(test_pid, {:event, :deployed, spec.image_id, Agent.get(swarm, & &1.tasks)})
      {:ok, "engine-new"}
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

    deployment =
      insert(:deployment,
        tenant: insert(:tenant, slug: "home"),
        app_template: insert(:app_template, slug: "redis", name: "Redis"),
        external_id: @service_id,
        status: :failed
      )

    %{deployment: deployment, swarm: swarm}
  end

  # Reclaims the deployment, then runs the release it planned the way the release queue
  # would. Returns what `reclaim/1` returned.
  defp reclaim_and_run(deployment) do
    result = Reclaim.reclaim(Deployments.get_deployment!(deployment.id))

    case result do
      {:ok, %Release{} = release} -> ReleaseRunner.run(release.id, owner: "reclaim-test")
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

  defp step(release, type) do
    Enum.find(Releases.get_release(release.id).steps, &(&1.type == type))
  end

  test "pulls the image before the Swarm service is removed, then deploys what it pulled",
       ctx do
    assert {:ok, %Release{plan: %{"kind" => "reclaim"}} = release} =
             reclaim_and_run(ctx.deployment)

    assert [
             {:pulled, image},
             {:service_removed, @service_id},
             {:deployed, image_id, []}
           ] = events()

    assert image_id == "sha256:" <> image
    assert Releases.get_release(release.id).status == :running

    row = Deployments.get_deployment!(ctx.deployment.id)
    assert row.external_id == "engine-new"
    assert Reclaim.stranded() == {:ok, []}
  end

  test "a pull that fails removes nothing and leaves the deployment reclaimable", ctx do
    stub(Homelab.Mocks.Orchestrator, :pull, fn _spec -> {:error, @registry_down} end)

    assert {:ok, release} = reclaim_and_run(ctx.deployment)

    assert events() == []
    assert Releases.get_release(release.id).status == :rolled_back
    assert step(release, :pull_image).status == :failed
    assert step(release, :remove_swarm_service).status == :pending

    row = Deployments.get_deployment!(ctx.deployment.id)
    assert {row.external_id, row.status} == {@service_id, :failed}
    assert {:ok, [%{service_id: @service_id}]} = Reclaim.stranded()

    # The registry is back: the same deployment is reclaimed.
    stub(Homelab.Mocks.Orchestrator, :pull, fn spec -> {:ok, "sha256:" <> spec.image} end)

    assert {:ok, retry} = reclaim_and_run(ctx.deployment)
    assert Releases.get_release(retry.id).status == :running
    assert Deployments.get_deployment!(ctx.deployment.id).external_id == "engine-new"
  end

  test "a config save while the Swarm task is still going is refused", ctx do
    test_pid = self()

    # The service is removed, and its task container is still there on the first look.
    stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> id, _opts ->
      send(test_pid, {:event, :service_removed, id})
      Agent.update(ctx.swarm, &%{&1 | service: false})
      {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts ->
        {:ok, []}

      "/containers/json?all=true&filters=" <> _rest, _opts ->
        tasks = Agent.get(ctx.swarm, & &1.tasks)

        if tasks != [] do
          saved = Deployments.reconverge_release(Deployments.get_deployment!(ctx.deployment.id))
          send(test_pid, {:saved, saved})
          Agent.update(ctx.swarm, &%{&1 | tasks: []})
        end

        {:ok, Enum.map(tasks, &%{"Id" => &1})}

      # The app's route network, and no Traefik.
      path, opts ->
        PlainEngineClient.get(path, opts)
    end)

    assert {:ok, release} = reclaim_and_run(ctx.deployment)

    assert_received {:saved, saved}
    assert saved == {:error, {:release_in_flight, ctx.deployment.id}}

    # One deploy, after the task had gone.
    assert [{:pulled, _}, {:service_removed, @service_id}, {:deployed, _, []}] = events()
    assert Releases.get_release(release.id).status == :running
  end

  test "a Start while the Swarm task is still going is refused", ctx do
    test_pid = self()

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts ->
        {:ok, []}

      "/containers/json?all=true&filters=" <> _rest, _opts ->
        started = Deployments.start_deployment(Deployments.get_deployment!(ctx.deployment.id))
        send(test_pid, {:started, started})
        {:ok, []}

      # The app's route network, and no Traefik.
      path, opts ->
        PlainEngineClient.get(path, opts)
    end)

    assert {:ok, release} = reclaim_and_run(ctx.deployment)

    assert_received {:started, {:error, {:release_in_flight, id}}}
    assert id == ctx.deployment.id
    assert Releases.get_release(release.id).status == :running
  end

  # The two-writer case: the Swarm task keeps running, so nothing is deployed beside it.
  test "a service that cannot be removed is not deployed beside", ctx do
    stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> _id, _opts ->
      {:error, {:http_error, 500, "daemon on fire"}}
    end)

    assert {:ok, release} = reclaim_and_run(ctx.deployment)

    assert [{:pulled, _}] = events()
    assert Releases.get_release(release.id).status == :rolled_back

    removal = step(release, :remove_swarm_service)
    assert removal.status == :failed
    assert removal.reason_message =~ "service_removal_failed"

    # Still naming the service, so it is still offered as stranded rather than lost.
    assert Deployments.get_deployment!(ctx.deployment.id).external_id == @service_id
    assert {:ok, [%{service_id: @service_id}]} = Reclaim.stranded()
  end

  test "a task that never stops is not raced", ctx do
    test_pid = self()

    # The service goes, and its task container stays.
    stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> id, _opts ->
      send(test_pid, {:event, :service_removed, id})
      Agent.update(ctx.swarm, &%{&1 | service: false})
      {:ok, %{}}
    end)

    assert {:ok, release} = reclaim_and_run(ctx.deployment)

    assert [{:pulled, _}, {:service_removed, @service_id}] = events()

    # The service is gone and nothing restores it, so this is not a clean rollback.
    assert Releases.get_release(release.id).status == :rollback_failed

    wait = step(release, :await_swarm_tasks)
    assert wait.status == :failed
    assert wait.reason_message =~ "tasks_still_running"

    removal = step(release, :remove_swarm_service)
    assert removal.status == :compensation_failed
    assert removal.reason_message =~ "swarm_service_not_restored"
  end

  test "a second Reclaim while one is in flight is refused before anything is removed",
       ctx do
    assert {:ok, first} = Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))

    assert {:error, {:redeploy_refused, {:release_in_flight, id}}} =
             Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))

    assert id == ctx.deployment.id
    assert events() == []
    assert Releases.driving_release(ctx.deployment.id).id == first.id
    assert Deployments.get_deployment!(ctx.deployment.id).external_id == @service_id
  end

  test "a deploy that fails after the removal says the Swarm service was not restored",
       ctx do
    stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:error, :daemon_refused} end)

    assert {:ok, release} = reclaim_and_run(ctx.deployment)

    assert [{:pulled, _}, {:service_removed, @service_id}] = events()

    assert Releases.get_release(release.id).status == :rollback_failed

    removal = step(release, :remove_swarm_service)
    assert removal.status == :compensation_failed
    assert removal.reason_message =~ "swarm_service_not_restored"
    assert removal.reason_message =~ @service_id

    row = Deployments.get_deployment!(ctx.deployment.id)
    assert {row.external_id, row.status} == {nil, :failed}
  end
end
