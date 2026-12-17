defmodule Homelab.Orchestrators.DockerSwarmTaskStateTest do
  @moduledoc """
  What a Swarm service's state is when no task of it is running.

  Swarm keeps the tasks that ended, and marks the ones it no longer means to run with a
  desired state past `running`. A service with no task Swarm means to run (one it has
  not created yet, one whose restart is waiting out its delay, one whose restart policy
  gave up) used to read as `:running`, because only tasks whose desired state was
  `running` were read, and no task meant `:running`. On docker 27.5.1, a first deploy
  whose task exits 1 read `:running` with health `:none` from 2.5s after create onward.

  The task frames below are the shapes that daemon returned.
  """

  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments.ReleaseStep
  alias Homelab.Deployments.ReleaseSteps.AwaitHealth
  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.SwarmDouble

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  @t0 "2026-12-17T20:45:43.9Z"
  @t1 "2026-12-17T20:45:46.3Z"
  @t2 "2026-12-17T20:45:51.3Z"
  @t3 "2026-12-17T20:45:58.8Z"

  defp service(replicas \\ 1) do
    %{
      "ID" => "svc1",
      "Version" => %{"Index" => 3},
      "Spec" => %{"Name" => "app", "Mode" => %{"Replicated" => %{"Replicas" => replicas}}}
    }
  end

  defp failed(id, at),
    do: SwarmDouble.task(id, "failed", "shutdown", at, err: "task: non-zero exit (1)")

  describe "get_service/1 with no task Swarm means to run" do
    test "a service Swarm has not created a task for yet is :pending" do
      SwarmDouble.start(service: service(), tasks: [])

      assert {:ok, %{state: :pending, health: :none}} = DockerSwarm.get_service("svc1")
    end

    test "a restart waiting out its delay is still coming up, not running" do
      SwarmDouble.start(
        service: service(),
        tasks: [failed("t1", @t0), SwarmDouble.task("t2", "preparing", "ready", @t1)]
      )

      assert {:ok, %{state: :pending, health: :starting}} = DockerSwarm.get_service("svc1")
    end

    test "a service whose restart policy gave up is :failed" do
      SwarmDouble.start(
        service: service(),
        tasks: [failed("t1", @t0), failed("t2", @t1), failed("t3", @t2), failed("t4", @t3)]
      )

      assert {:ok, %{state: :failed, health: :unhealthy}} = DockerSwarm.get_service("svc1")
    end

    test "the newest task decides: an old failure under a later shutdown is :stopped" do
      SwarmDouble.start(
        service: service(),
        tasks: [failed("t1", @t0), SwarmDouble.task("t2", "complete", "shutdown", @t1)]
      )

      assert {:ok, %{state: :stopped, health: :none}} = DockerSwarm.get_service("svc1")
    end

    test "a service scaled to zero with no tasks is :stopped" do
      SwarmDouble.start(service: service(0), tasks: [])

      assert {:ok, %{state: :stopped}} = DockerSwarm.get_service("svc1")
    end

    test "a task whose creation time cannot be read fails the lookup with the reason" do
      SwarmDouble.start(
        service: service(),
        tasks: [SwarmDouble.task("t1", "failed", "shutdown", "yesterday")]
      )

      assert {:error, {:unreadable_time, "yesterday", _}} = DockerSwarm.get_service("svc1")
    end
  end

  describe "list_services/0" do
    test "reads every service's tasks in one call, and states each from its own" do
      test_pid = self()
      up = Map.put(service(), "ID", "svc-up")
      down = Map.put(service(), "ID", "svc-down")

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services?" <> _, _opts ->
          {:ok, [up, down]}

        "/tasks?filters=" <> filters, _opts ->
          send(test_pid, {:tasks_filters, filters |> URI.decode() |> Jason.decode!()})

          {:ok,
           [
             SwarmDouble.task("a", "running", "running", @t0, service: "svc-up"),
             SwarmDouble.task("b", "failed", "shutdown", @t0, service: "svc-down")
           ]}
      end)

      assert {:ok, [%{id: "svc-up", state: :running}, %{id: "svc-down", state: :failed}]} =
               DockerSwarm.list_services()

      assert_received {:tasks_filters, %{"service" => ["svc-up", "svc-down"]}}
      refute_received {:tasks_filters, _}
    end

    test "a tasks call that fails fails the listing with the reason" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services?" <> _, _opts -> {:ok, [service()]}
        "/tasks?" <> _, _opts -> {:error, {:connection_error, :econnrefused}}
      end)

      assert {:error, {:connection_error, :econnrefused}} = DockerSwarm.list_services()
    end
  end

  # The release's AwaitHealth step polls `get_service/1`. On a first deploy (the service
  # is created, and the deploy returns its id at once) it must hold until a task runs.
  describe "AwaitHealth on a first Swarm deploy" do
    setup do
      Application.put_env(:homelab, :await_health_interval_ms, 1)
      stub(Homelab.Mocks.Orchestrator, :get_service, &DockerSwarm.get_service/1)
      on_exit(fn -> Application.delete_env(:homelab, :await_health_interval_ms) end)

      template = insert(:app_template, slug: "app", health_check: nil)
      app = insert(:deployment, app_template: template, status: :deploying, external_id: "svc1")
      %{app: app}
    end

    test "does not pass while the only task keeps failing and restarting", %{app: app} do
      tasks_over_time([
        [SwarmDouble.task("t1", "pending", "running", @t0)],
        [failed("t1", @t0), SwarmDouble.task("t2", "ready", "ready", @t1)]
      ])

      assert {:error, {:health_timeout, _}} =
               AwaitHealth.run(step(%{"timeout_ms" => 50}), %{release: nil, deployment: app})
    end

    test "passes once a task is running, and not before", %{app: app} do
      running = [failed("t1", @t0), SwarmDouble.task("t2", "running", "running", @t1)]

      reads =
        tasks_over_time([
          [],
          [SwarmDouble.task("t1", "pending", "running", @t0)],
          [failed("t1", @t0), SwarmDouble.task("t2", "ready", "ready", @t1)],
          running
        ])

      assert {:ok, %{"healthy" => true}} =
               AwaitHealth.run(step(%{"timeout_ms" => 5_000}), %{release: nil, deployment: app})

      # Every earlier set was read before it passed.
      assert Agent.get(reads, & &1) == [running]
    end
  end

  defp step(handle), do: %ReleaseStep{resource_handle: handle}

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
end
