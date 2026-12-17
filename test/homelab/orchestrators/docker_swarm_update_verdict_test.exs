defmodule Homelab.Orchestrators.DockerSwarmUpdateVerdictTest do
  @moduledoc """
  Redeploying over an existing Swarm service: the deploy returns Swarm's own verdict on
  the update, read from the service's `UpdateStatus`.

  The Docker client is backed by a small Swarm double (an Agent). Before the update is
  posted it reports the service as it was. After, every read of the service takes the
  next frame of a script the test gives, and the last frame repeats. A frame says what
  `UpdateStatus` is, which tasks exist, and which of them run the service's current spec
  (what `_up-to-date` answers).
  """

  use ExUnit.Case, async: false

  import Mox

  @moduletag :capture_log

  alias Homelab.Orchestrators.DockerSwarm

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    on_exit(fn -> Application.delete_env(:homelab, :await_health_interval_ms) end)
    :ok
  end

  @started_at "2026-12-17T19:49:49.575412913Z"
  @before_update "2026-12-17T19:40:00.1Z"
  @during_update "2026-12-17T19:49:50.25Z"

  describe "a failed update" do
    test "is rolled back, and the deploy fails once the previous version runs again" do
      swarm =
        start_swarm([
          frame(updating(), [old("t-old", "shutdown"), new("t-new", "starting")], ["t-new"]),
          frame(rollback_started(), [old("t-old", "shutdown"), new_failed("t-new")], ["t-old"]),
          # Swarm reports the rollback complete before the task it put back is running.
          frame(rollback_completed(), rolled_back_tasks("preparing"), ["t-old", "t-back"]),
          frame(rollback_completed(), rolled_back_tasks("running"), ["t-old", "t-back"])
        ])

      assert {:error, {:update_rolled_back, "svc1", [reason]}} = DockerSwarm.deploy(spec())
      assert reason =~ "t-new"
      assert reason =~ "task: non-zero exit (1)"
      assert frames_left(swarm) == []
    end

    test "whose previous version does not come back is reported with both reasons" do
      start_swarm([
        frame(rollback_completed(), rolled_back_tasks("failed"), ["t-old", "t-back"])
      ])

      assert {:error,
              {:previous_not_restored, "svc1", [previous],
               {:update_rolled_back, "svc1", [reason]}}} = DockerSwarm.deploy(spec())

      assert previous =~ "t-back"
      assert reason =~ "t-new"
    end

    # Task history keeps failures from long before this deploy. Only a task this update
    # (or its rollback) created says anything about whether the previous version is back.
    test "an old failure from before this update does not count against the previous version" do
      start_swarm([
        frame(
          rollback_completed(),
          [task("t-ancient", "failed", "shutdown", @before_update, "task: non-zero exit (2)")] ++
            rolled_back_tasks("running"),
          ["t-ancient", "t-old", "t-back"]
        )
      ])

      assert {:error, {:update_rolled_back, "svc1", _reasons}} = DockerSwarm.deploy(spec())
    end

    test "that Swarm pauses fails the deploy, naming the state and Swarm's message" do
      start_swarm([
        frame(updating(), [new("t-new", "starting")], ["t-new"]),
        frame(status("paused", "update paused due to failure of task t-new"), [], [])
      ])

      assert {:error,
              {:update_not_completed, "svc1", "paused",
               "update paused due to failure of task t-new"}} = DockerSwarm.deploy(spec())
    end

    test "whose rollback Swarm pauses fails the deploy" do
      start_swarm([
        frame(status("rollback_paused", "rollback paused due to failure of task t-back"), [], [])
      ])

      assert {:error,
              {:update_not_completed, "svc1", "rollback_paused",
               "rollback paused due to failure of task t-back"}} = DockerSwarm.deploy(spec())
    end

    test "in a state Swarm does not define fails loudly" do
      start_swarm([frame(status("sideways", "?"), [], [])])

      assert {:error, {:update_not_completed, "svc1", "sideways", "?"}} =
               DockerSwarm.deploy(spec())
    end

    test "a daemon that stops answering mid-wait fails the deploy with the reason" do
      start_swarm([frame(updating(), [], []), :unreachable])

      assert {:error, {:update_verdict_unknown, _service, {:connection_error, :econnrefused}}} =
               DockerSwarm.deploy(spec())
    end
  end

  describe "a successful update" do
    test "returns only once Swarm reports it completed" do
      swarm =
        start_swarm([
          # Read straight after the post: Swarm has reset the status and its updater has
          # not started yet. The running task is still on the previous spec.
          frame(nil, [old("t-old", "running")], []),
          frame(updating(), [old("t-old", "shutdown"), new("t-new", "starting")], ["t-new"]),
          frame(status("completed", "update completed"), [new("t-new", "running")], ["t-new"])
        ])

      assert {:ok, "svc1"} = DockerSwarm.deploy(spec())
      assert frames_left(swarm) == []
    end

    # A change Swarm does not roll tasks for (service labels, or the same spec again)
    # leaves `UpdateStatus` unset for good: there is no verdict coming.
    test "that changes no task succeeds without a verdict to wait for" do
      start_swarm([frame(nil, [old("t-old", "running")], ["t-old"])])

      assert {:ok, "svc1"} = DockerSwarm.deploy(spec())
    end
  end

  describe "what the update asks Swarm for" do
    test "stop the old task first, and roll back to it, stopping first, if the new one fails" do
      swarm =
        start_swarm([
          frame(status("completed", "update completed"), [new("t-new", "running")], ["t-new"])
        ])

      spec = Map.put(spec(), :health_check, %{"Test" => ["CMD-SHELL", "true"]})
      assert {:ok, "svc1"} = DockerSwarm.deploy(spec)

      assert [body] = posted_updates(swarm)

      assert %{"Order" => "stop-first", "FailureAction" => "rollback", "Parallelism" => 1} =
               body["UpdateConfig"]

      assert %{"Order" => "stop-first", "Parallelism" => 1} = body["RollbackConfig"]
    end
  end

  # --- The Swarm double ---

  defp start_swarm(frames) do
    {:ok, swarm} =
      Agent.start_link(fn ->
        %{posted: [], frames: frames, frame: nil}
      end)

    stub(Homelab.Mocks.DockerClient, :post_stream, Homelab.SwarmDouble.pull())

    stub(Homelab.Mocks.DockerClient, :post, fn
      "/services/create", _body, _opts ->
        {:error, {:conflict, %{"message" => "name conflicts with an existing object"}}}

      "/services/" <> rest, body, _opts ->
        assert rest =~ "/update?version="
        Agent.update(swarm, &%{&1 | posted: &1.posted ++ [body]})
        {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

      "/networks/" <> _, _opts ->
        {:ok, %{"Driver" => "overlay"}}

      "/services/" <> _, _opts ->
        read_service(swarm)

      "/tasks?filters=" <> filters, _opts ->
        read_tasks(swarm, filters |> URI.decode() |> Jason.decode!())
    end)

    swarm
  end

  defp read_service(swarm) do
    Agent.get_and_update(swarm, fn
      %{posted: []} = state ->
        {{:ok, service(status("completed", "update completed"))}, state}

      %{frames: [frame | rest]} = state ->
        {frame_service(frame), %{state | frames: rest, frame: frame}}

      %{frames: [], frame: frame} = state ->
        {frame_service(frame), state}
    end)
  end

  defp frame_service(:unreachable), do: {:error, {:connection_error, :econnrefused}}
  # Posting an update keeps the spec it replaced as `PreviousSpec` (swarmkit
  # manager/controlapi/service.go, UpdateService).
  defp frame_service(frame),
    do: {:ok, Map.put(service(frame.status), "PreviousSpec", %{"Name" => "myapp"})}

  defp read_tasks(swarm, filters) do
    %{tasks: tasks, current: current} = Agent.get(swarm, & &1.frame)
    assert filters["service"] == ["svc1"]

    tasks =
      if Map.has_key?(filters, "_up-to-date"),
        do: Enum.filter(tasks, &(&1["ID"] in current)),
        else: tasks

    {:ok, tasks}
  end

  defp frames_left(swarm), do: Agent.get(swarm, & &1.frames)
  defp posted_updates(swarm), do: Agent.get(swarm, & &1.posted)

  defp frame(status, tasks, current), do: %{status: status, tasks: tasks, current: current}

  defp service(update_status) do
    %{
      "ID" => "svc1",
      "Version" => %{"Index" => 11},
      "Spec" => %{"Name" => "myapp"},
      "UpdateStatus" => update_status
    }
  end

  defp status(state, message),
    do: %{"State" => state, "Message" => message, "StartedAt" => @started_at}

  defp updating, do: status("updating", "update in progress")

  defp rollback_started,
    do:
      status(
        "rollback_started",
        "update rolled back due to failure or early termination of task t-new"
      )

  # Swarm overwrites the message when the rollback completes; the reason is on the task.
  defp rollback_completed, do: status("rollback_completed", "rollback completed")

  # The task the update shut down, the replacement that failed, and the task the
  # rollback put back on the previous spec.
  defp rolled_back_tasks(back_state) do
    [
      old("t-old", "shutdown"),
      new_failed("t-new"),
      task("t-back", back_state, "running", @during_update, back_err(back_state))
    ]
  end

  defp back_err("failed"), do: "task: non-zero exit (3)"
  defp back_err(_state), do: nil

  defp old("t-old", "shutdown"),
    do: task("t-old", "shutdown", "shutdown", @before_update, nil)

  defp old(id, state), do: task(id, state, "running", @before_update, nil)
  defp new(id, state), do: task(id, state, "running", @during_update, nil)

  defp new_failed(id),
    do: task(id, "failed", "shutdown", @during_update, "task: non-zero exit (1)")

  defp task(id, state, desired, created_at, err) do
    %{
      "ID" => id,
      "Slot" => 1,
      "CreatedAt" => created_at,
      "DesiredState" => desired,
      "Status" => %{"State" => state, "Err" => err}
    }
  end

  defp spec do
    %{
      service_name: "myapp",
      image: "nginx:alpine",
      image_source: :registry,
      env: %{},
      volumes: [],
      network: "myapp_net",
      ports: [],
      labels: %{"homelab.managed" => "true", "homelab.deployment_id" => "42"},
      replicas: 1,
      memory_limit: 0,
      cpu_limit: 0
    }
  end
end
