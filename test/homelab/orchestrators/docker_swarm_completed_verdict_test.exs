defmodule Homelab.Orchestrators.DockerSwarmCompletedVerdictTest do
  @moduledoc """
  An update Swarm reports `completed` is checked against the service and its tasks
  before the call succeeds.

    * Swarm can write `completed` over the `rollback_completed` of an update it rolled
      back (docker 27.5.1, 2 failed publishes in 14). The service then holds the previous
      spec and no `PreviousSpec`, and the call reports the rollback.
    * Otherwise the call succeeds once a task on the current spec runs in every slot.
    * A task this update created on the current spec that ended fails the update, and
      the update is rolled back with Swarm's `rollback=previous`.

  The frames are the shapes docker 27.5.1 returned on dind (see the PR).
  """

  use ExUnit.Case, async: false

  import Mox

  @moduletag :capture_log

  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.SwarmDouble

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    on_exit(fn -> Application.delete_env(:homelab, :await_health_interval_ms) end)
    :ok
  end

  @started_at "2026-12-17T22:20:17.655537547Z"
  @before "2026-12-17T22:20:15.897492734Z"
  @during "2026-12-17T22:20:17.659177248Z"
  @replaced "2026-12-17T22:20:22.744820753Z"
  @rollback_at "2026-12-17T22:20:30.1Z"
  @after_rollback "2026-12-17T22:20:30.2Z"

  @networks %{"homelab-iab-internal" => "ingress-id"}

  defp service do
    %{
      "ID" => "svc1",
      "Version" => %{"Index" => 40},
      "Spec" => %{
        "Name" => "app",
        "TaskTemplate" => %{
          "ContainerSpec" => %{"Image" => "alpine:3"},
          "Networks" => [%{"Target" => "app-net-id"}]
        }
      }
    }
  end

  defp status(state, message, started_at \\ @started_at),
    do: %{"State" => state, "Message" => message, "StartedAt" => started_at}

  defp completed, do: status("completed", "update completed")

  defp old(state, desired), do: SwarmDouble.task("t-old", state, desired, @before)

  defp new_failed,
    do: SwarmDouble.task("t-new", "failed", "shutdown", @during, err: "task: non-zero exit (3)")

  defp start(frames),
    do: SwarmDouble.start(service: service(), tasks: [old("running", "running")], frames: frames)

  describe "completed, with no PreviousSpec left" do
    # What docker 27.5.1 showed after a publish it had rolled back and then labelled
    # "update completed": the failed task ran the published spec (not up to date), the
    # task Swarm placed next runs the previous one.
    defp relabelled(back_state) do
      SwarmDouble.frame(
        completed(),
        [
          old("shutdown", "shutdown"),
          new_failed(),
          SwarmDouble.task("t-back", back_state, "running", @replaced)
        ],
        ["t-old", "t-back"],
        %{"PreviousSpec" => nil}
      )
    end

    test "is a rollback: the restart fails with why the new task failed" do
      swarm = start([relabelled("assigned"), relabelled("running")])

      assert {:error, {:update_rolled_back, "svc1", [reason]}} = DockerSwarm.restart("svc1")
      assert reason =~ "t-new: failed: task: non-zero exit (3)"
      assert SwarmDouble.frames_left(swarm) == []
    end

    test "is a rollback: the publish fails, and posts nothing more" do
      swarm =
        SwarmDouble.start(
          service: service(),
          tasks: [old("running", "running")],
          networks: @networks,
          frames: [relabelled("running")]
        )

      assert {:error, {:ingress_update_failed, "svc1", {:update_rolled_back, "svc1", [_]}}} =
               DockerSwarm.publish("svc1", "homelab-iab-internal")

      assert length(SwarmDouble.posted(swarm)) == 1
    end

    test "whose previous version fails too is reported with both reasons" do
      start([relabelled("failed")])

      assert {:error,
              {:previous_not_restored, "svc1", [previous],
               {:update_rolled_back, "svc1", [reason]}}} = DockerSwarm.restart("svc1")

      assert previous =~ "t-back"
      assert reason =~ "t-new"
    end
  end

  describe "completed, on the posted spec" do
    test "succeeds only once the new task runs" do
      swarm =
        start([
          SwarmDouble.frame(
            completed(),
            [
              old("shutdown", "shutdown"),
              SwarmDouble.task("t-new", "starting", "running", @during)
            ],
            ["t-new"]
          ),
          SwarmDouble.frame(
            completed(),
            [
              old("shutdown", "shutdown"),
              SwarmDouble.task("t-new", "running", "running", @during)
            ],
            ["t-new"]
          )
        ])

      assert :ok = DockerSwarm.restart("svc1")
      assert SwarmDouble.frames_left(swarm) == []
      assert [_restart] = SwarmDouble.posted_paths(swarm)
    end

    # A task that ran past Swarm's Monitor window and then failed: Swarm completed the
    # update and leaves the failed spec in place.
    defp failed_after_completed do
      SwarmDouble.frame(
        completed(),
        [
          old("shutdown", "shutdown"),
          new_failed(),
          SwarmDouble.task("t-retry", "ready", "ready", @replaced)
        ],
        ["t-new", "t-retry"]
      )
    end

    defp rolled_back(back_state, state \\ "rollback_completed") do
      SwarmDouble.frame(
        status(state, "rollback completed", @rollback_at),
        [
          old("shutdown", "shutdown"),
          new_failed(),
          SwarmDouble.task("t-retry", "shutdown", "shutdown", @replaced),
          SwarmDouble.task("t-back", back_state, "running", @after_rollback)
        ],
        ["t-old", "t-back"]
      )
    end

    test "whose new task ended is rolled back with rollback=previous, and fails" do
      swarm =
        start([
          failed_after_completed(),
          SwarmDouble.frame(
            status("rollback_started", "manually requested rollback", @rollback_at),
            [old("shutdown", "shutdown"), new_failed()],
            []
          ),
          rolled_back("preparing"),
          rolled_back("running")
        ])

      assert {:error, {:update_rolled_back, "svc1", [reason]}} = DockerSwarm.restart("svc1")
      assert reason =~ "t-new: failed: task: non-zero exit (3)"

      assert [restart, rollback] = SwarmDouble.posted_paths(swarm)
      refute restart =~ "rollback="
      assert rollback =~ "/services/svc1/update?version=40&rollback=previous"
      assert SwarmDouble.frames_left(swarm) == []
    end

    test "whose rollback Swarm also labels completed is still a failure" do
      start([failed_after_completed(), rolled_back("running", "completed")])

      assert {:error, {:update_rolled_back, "svc1", [_reason]}} = DockerSwarm.restart("svc1")
    end

    test "whose rollback brings back a version that fails reports both reasons" do
      start([failed_after_completed(), rolled_back("failed")])

      assert {:error,
              {:previous_not_restored, "svc1", [previous],
               {:update_rolled_back, "svc1", [reason]}}} = DockerSwarm.restart("svc1")

      assert previous =~ "t-back"
      assert reason =~ "t-new"
    end

    test "whose rollback Swarm pauses fails with Swarm's state and message" do
      start([
        failed_after_completed(),
        SwarmDouble.frame(
          status(
            "rollback_paused",
            "rollback paused due to failure of task t-back",
            @rollback_at
          ),
          [],
          []
        )
      ])

      assert {:error,
              {:update_not_completed, "svc1", "rollback_paused",
               "rollback paused due to failure of task t-back"}} = DockerSwarm.restart("svc1")
    end
  end
end
