defmodule Homelab.Orchestrators.ServiceRunTest do
  @moduledoc """
  What `get_service/1` says about a workload's current runs (`:runs`, `:started_at`),
  which the release's AwaitHealth step reads to count a workload without a healthcheck
  as up (`AwaitHealth.up?/3`), on Docker Engine and on Swarm.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments.ReleaseStep
  alias Homelab.Deployments.ReleaseSteps.AwaitHealth
  alias Homelab.Orchestrators.{DockerEngine, DockerSwarm}
  alias Homelab.SwarmDouble

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  describe "Docker Engine" do
    defp inspected(state, restart_count) do
      expect(Homelab.Mocks.DockerClient, :get, fn "/containers/cid/json", _opts ->
        {:ok,
         %{"Id" => "cid", "Name" => "/web", "RestartCount" => restart_count, "State" => state}}
      end)

      DockerEngine.get_service("cid")
    end

    test "a running container's run is its start and restart count" do
      started = "2026-12-18T12:00:00.123456789Z"

      assert {:ok, %{state: :running, started_at: at, runs: [{^started, 0}]}} =
               inspected(%{"Running" => true, "StartedAt" => started}, 0)

      assert at == ~U[2026-12-18 12:00:00.123456Z]
    end

    test "a container the daemon is restarting has a new run and no start time yet" do
      started = "2026-12-18T12:00:00Z"

      assert {:ok, %{state: :running, started_at: nil, runs: [{^started, 1}]}} =
               inspected(
                 %{"Running" => true, "Restarting" => true, "StartedAt" => started},
                 1
               )
    end

    test "the restarts since someone last started it, and what it last exited with" do
      started = "2026-12-18T12:00:00Z"

      assert {:ok, %{restarts: 4, exit_code: 3}} =
               inspected(
                 %{
                   "Running" => true,
                   "Restarting" => true,
                   "StartedAt" => started,
                   "ExitCode" => 3
                 },
                 4
               )

      # The daemon reports 0 for a run that has not ended.
      assert {:ok, %{restarts: 4, exit_code: nil}} =
               inspected(%{"Running" => true, "StartedAt" => started, "ExitCode" => 0}, 4)
    end

    test "an exited container has no run" do
      assert {:ok, %{state: :stopped, started_at: nil, runs: []}} =
               inspected(%{"Running" => false, "StartedAt" => "2026-12-18T12:00:00Z"}, 0)
    end

    test "a start time it cannot read is an error" do
      assert {:error, {:unreadable_start_time, "yesterday", _}} =
               inspected(%{"Running" => true, "StartedAt" => "yesterday"}, 0)
    end
  end

  defp service do
    %{
      "ID" => "svc1",
      "Version" => %{"Index" => 3},
      "Spec" => %{"Name" => "app", "Mode" => %{"Replicated" => %{"Replicas" => 1}}}
    }
  end

  defp running_task(id, since),
    do:
      put_in(
        SwarmDouble.task(id, "running", "running", "2026-12-18T11:59:00Z")["Status"]["Timestamp"],
        DateTime.to_iso8601(since)
      )

  defp failed_task(id),
    do: SwarmDouble.task(id, "failed", "shutdown", "2026-12-18T11:59:00Z", err: "exit (1)")

  # Each read of the service's tasks takes the next set; the last set repeats.
  defp tasks_over_time(sets) do
    {:ok, reads} = Agent.start_link(fn -> sets end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services/" <> _, _opts ->
        {:ok, service()}

      "/tasks?filters=" <> filters, _opts ->
        tasks =
          Agent.get_and_update(reads, fn
            [only] -> {only, [only]}
            [next | rest] -> {next, rest}
          end)

        {:ok, SwarmDouble.filter_tasks(tasks, filters |> URI.decode() |> Jason.decode!())}
    end)

    reads
  end

  describe "Docker Swarm" do
    test "a service's runs are its running tasks, started when the latest began running" do
      earlier = ~U[2026-12-18 12:00:00.000000Z]
      later = ~U[2026-12-18 12:00:05.000000Z]

      tasks_over_time([
        [failed_task("t0"), running_task("t1", earlier), running_task("t2", later)]
      ])

      assert {:ok, %{state: :running, started_at: ^later, runs: runs}} =
               DockerSwarm.get_service("svc1")

      assert Enum.sort(runs) == ["t1", "t2"]
    end
  end

  # A first Swarm deploy creates the service and returns its id at once; AwaitHealth then
  # holds the release until the task is up.
  describe "AwaitHealth on a first Swarm deploy, with a 300ms window" do
    setup do
      for {key, value} <- [await_health_interval_ms: 5, await_health_stable_ms: 300] do
        previous = Application.fetch_env(:homelab, key)
        Application.put_env(:homelab, key, value)

        on_exit(fn ->
          case previous do
            {:ok, v} -> Application.put_env(:homelab, key, v)
            :error -> Application.delete_env(:homelab, key)
          end
        end)
      end

      stub(Homelab.Mocks.Orchestrator, :get_service, &DockerSwarm.get_service/1)

      template = insert(:app_template, slug: "app", health_check: nil)
      app = insert(:deployment, app_template: template, status: :deploying, external_id: "svc1")
      %{app: app}
    end

    defp await(app),
      do:
        AwaitHealth.run(%ReleaseStep{resource_handle: %{"timeout_ms" => 5_000}}, %{
          release: nil,
          deployment: app
        })

    test "a task that is replaced inside the window fails the step at once", %{app: app} do
      now = DateTime.utc_now()

      tasks_over_time([
        [running_task("t1", now)],
        [failed_task("t1"), running_task("t2", now)]
      ])

      assert {:error, {:restarted_before_up, _}} = await(app)
    end

    test "a task running through the window passes, and not before", %{app: app} do
      tasks_over_time([[running_task("t1", DateTime.utc_now())]])

      started = System.monotonic_time(:millisecond)
      assert {:ok, %{"healthy" => true}} = await(app)
      assert System.monotonic_time(:millisecond) - started >= 250
    end
  end
end
