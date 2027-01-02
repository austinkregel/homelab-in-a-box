defmodule Homelab.Deployments.ReclaimStuckTasksTest do
  @moduledoc """
  A Reclaim whose Swarm service was removed but whose task containers did not go within
  the wait.

  The service is gone and nothing restores it, so the release does not settle as rolled
  back. The task containers are still the deployment's workload: the deployment stays on
  the stranded list with them, nothing but a Reclaim is planned for it while they run,
  and a second Reclaim finishes the move once they have gone.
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

    # Removing the service leaves its task container running.
    {:ok, swarm} = Agent.start_link(fn -> %{service: true, tasks: [@task_id]} end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts ->
        if Agent.get(swarm, & &1.service),
          do: {:ok, [%{"ID" => @service_id, "Spec" => %{"Name" => "homelab_home_redis"}}]},
          else: {:ok, []}

      "/containers/json?all=true&filters=" <> _rest, _opts ->
        {:ok, Enum.map(Agent.get(swarm, & &1.tasks), &task_container/1)}

      # The app's route network, and no Traefik.
      path, opts ->
        PlainEngineClient.get(path, opts)
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> id, _opts ->
      if Agent.get(swarm, & &1.service) do
        send(test_pid, {:event, :service_removed, id})
        Agent.update(swarm, &%{&1 | service: false})
        {:ok, %{}}
      else
        {:error, {:not_found, %{"message" => "service #{id} not found"}}}
      end
    end)

    Homelab.Mocks.Orchestrator
    |> stub(:pull, fn spec -> {:ok, "sha256:" <> spec.image} end)
    |> stub(:deploy, fn spec ->
      send(test_pid, {:event, :deployed, Agent.get(swarm, & &1.tasks)})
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

    deployment =
      insert(:deployment,
        tenant: insert(:tenant, slug: "home"),
        app_template: insert(:app_template, slug: "redis", name: "Redis"),
        external_id: @service_id,
        status: :failed
      )

    %{deployment: deployment, swarm: swarm}
  end

  defp task_container(id) do
    %{"Id" => id, "Labels" => %{"com.docker.swarm.service.id" => @service_id}}
  end

  defp reload(deployment), do: Deployments.get_deployment!(deployment.id)

  defp reclaim_and_run(deployment) do
    assert {:ok, %Release{} = release} = Reclaim.reclaim(reload(deployment))
    ReleaseRunner.run(release.id, owner: "stuck-tasks-test")
    Releases.get_release(release.id)
  end

  defp events do
    receive do
      {:event, _, _} = event -> [Tuple.delete_at(event, 0) | events()]
    after
      0 -> []
    end
  end

  test "the release says the Swarm service was removed and not restored", ctx do
    release = reclaim_and_run(ctx.deployment)

    assert [{:service_removed, @service_id}] = events()
    assert release.status == :rollback_failed

    removal = Enum.find(release.steps, &(&1.type == :remove_swarm_service))
    assert removal.status == :compensation_failed
    assert removal.reason_message =~ "swarm_service_not_restored"

    assert [waited] = Enum.filter(release.steps, &(&1.status == :failed))
    assert waited.reason_message =~ "tasks_still_running"
    assert waited.reason_message =~ @task_id
  end

  test "it stays on the stranded list, with the task containers still running", ctx do
    _release = reclaim_and_run(ctx.deployment)

    assert reload(ctx.deployment).external_id == @service_id

    assert {:ok, [entry]} = Reclaim.stranded()
    assert entry.deployment.id == ctx.deployment.id
    assert entry.service_id == @service_id
    assert entry.service_name == nil
    assert [%{"Id" => @task_id}] = entry.containers
  end

  test "nothing but a Reclaim is planned for it while the task containers run", ctx do
    _release = reclaim_and_run(ctx.deployment)

    assert Deployments.start_deployment(reload(ctx.deployment)) ==
             {:error, {:stranded_on_swarm, ctx.deployment.id, @service_id}}

    assert Deployments.reconverge_release(reload(ctx.deployment)) ==
             {:error, {:stranded_on_swarm, ctx.deployment.id, @service_id}}

    assert Deployments.redeploy(reload(ctx.deployment)) ==
             {:error, {:stranded_on_swarm, ctx.deployment.id, @service_id}}
  end

  test "a second Reclaim finishes the move once the task containers have gone", ctx do
    _first = reclaim_and_run(ctx.deployment)
    _ = events()

    Agent.update(ctx.swarm, &%{&1 | tasks: []})

    second = reclaim_and_run(ctx.deployment)

    assert second.status == :running
    assert [{:deployed, []}] = events()
    assert "engine-" <> _ = reload(ctx.deployment).external_id
    assert Reclaim.stranded() == {:ok, []}
  end

  # Gone on their own: nothing of the Swarm workload is left, so the deployment is off the
  # stranded list and an ordinary Start deploys it.
  test "once the task containers have gone on their own, a Start deploys it", ctx do
    _first = reclaim_and_run(ctx.deployment)
    _ = events()

    Agent.update(ctx.swarm, &%{&1 | tasks: []})
    assert Reclaim.stranded() == {:ok, []}

    assert {:ok, %Release{} = start} = Deployments.start_deployment(reload(ctx.deployment))
    ReleaseRunner.run(start.id, owner: "stuck-tasks-test")

    assert Releases.get_release(start.id).status == :running
    assert [{:deployed, []}] = events()
  end
end
