defmodule Homelab.Deployments.SwarmRollbackRestoresStatusTest do
  @moduledoc """
  A failed redeploy on Docker Swarm: Swarm stops the old task, the new one fails, and
  Swarm rolls the service back to the previous spec. The old task's stop reaches the
  Docker event listener, which marks the row stopped. Once the previous version is
  running again, the row has to say so, or it runs with its row saying otherwise and
  its route cut.

  The release runs the real `DockerSwarm` driver over a Swarm double: after the update is
  posted, each read of the service takes the next frame of the test's script.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.ReleaseRunner
  alias Homelab.Orchestrators.DockerSwarm

  setup :set_mox_global
  setup :verify_on_exit!

  @started_at "2026-12-17T19:49:49.575412913Z"

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    Application.put_env(:homelab, :await_health_timeout_ms, 50)

    # Swarm is the active orchestrator, so the deployment's service is its own and the
    # release does not ask whether it is stranded on one.
    Application.put_env(:homelab, :orchestrator, DockerSwarm)

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, Homelab.Mocks.Orchestrator)
      Application.delete_env(:homelab, :ingress_proxy_ensurer)
      Application.delete_env(:homelab, :await_health_interval_ms)
      Application.delete_env(:homelab, :await_health_timeout_ms)
    end)

    template =
      insert(:app_template,
        slug: "app",
        required_env: [],
        default_env: %{},
        volumes: [],
        ports: []
      )

    app =
      insert(:deployment,
        app_template: template,
        domain: nil,
        status: :running,
        external_id: "svc-app"
      )

    %{app: app}
  end

  test "a rolled-back update gets the previous version's row back", %{app: app} do
    swarm(app, [
      frame(status("updating", "update in progress"), []),
      frame(status("rollback_completed", "rollback completed"), rolled_back("running"))
    ])

    assert {:ok, release} = Deployments.reconverge_release(app)
    assert {:cancel, {:rolled_back, message}} = ReleaseRunner.run(release.id, owner: "t")
    assert message =~ "update_rolled_back"
    assert message =~ "task: non-zero exit (1)"

    app = Deployments.get_deployment!(app.id)
    assert app.status == :running
    assert app.external_id == "svc-app"
    assert app.error_message == nil
  end

  test "a previous version that did not come back keeps what the listener wrote", %{app: app} do
    swarm(app, [
      frame(status("rollback_completed", "rollback completed"), rolled_back("failed"))
    ])

    assert {:ok, release} = Deployments.reconverge_release(app)
    assert {:cancel, {:rolled_back, message}} = ReleaseRunner.run(release.id, owner: "t")
    assert message =~ "previous_not_restored"

    app = Deployments.get_deployment!(app.id)
    assert app.status == :stopped
    assert app.external_id == "svc-app"
  end

  # --- The Swarm double ---

  defp swarm(app, frames) do
    {:ok, swarm} = Agent.start_link(fn -> %{posted?: false, frames: frames, frame: nil} end)

    stub(Homelab.Mocks.DockerClient, :post_stream, Homelab.SwarmDouble.pull())

    stub(Homelab.Mocks.DockerClient, :post, fn
      "/services/create", _body, _opts ->
        {:error, {:conflict, %{"message" => "name conflicts with an existing object"}}}

      "/services/" <> _update, _body, _opts ->
        # Swarm stops the old task first; the listener records that stop.
        {:ok, _} =
          Deployments.transition_status(Deployments.get_deployment!(app.id), :stopped, [:running])

        Agent.update(swarm, &%{&1 | posted?: true})
        {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

      "/networks/" <> _, _opts ->
        {:ok, %{"Driver" => "overlay"}}

      "/services/" <> _, _opts ->
        {:ok, service(next_frame(swarm))}

      "/tasks?filters=" <> filters, _opts ->
        {:ok, tasks(swarm, filters |> URI.decode() |> Jason.decode!())}
    end)
  end

  defp next_frame(swarm) do
    Agent.get_and_update(swarm, fn
      %{posted?: false} = state -> {status("completed", "update completed"), state}
      %{frames: [frame | rest]} = state -> {frame.status, %{state | frames: rest, frame: frame}}
      %{frames: [], frame: frame} = state -> {frame.status, state}
    end)
  end

  defp tasks(swarm, filters) do
    frame = Agent.get(swarm, & &1.frame) || %{tasks: []}

    tasks =
      if Map.has_key?(filters, "_up-to-date"),
        do: Enum.filter(frame.tasks, &(&1["ID"] in ["t-old", "t-back"])),
        else: frame.tasks

    case filters["desired-state"] do
      nil -> tasks
      states -> Enum.filter(tasks, &(&1["DesiredState"] in states))
    end
  end

  defp frame(status, tasks), do: %{status: status, tasks: tasks}

  defp service(update_status) do
    %{
      "ID" => "svc-app",
      "Version" => %{"Index" => 11},
      "Spec" => %{"Name" => "app"},
      "UpdateStatus" => update_status
    }
  end

  defp status(state, message),
    do: %{"State" => state, "Message" => message, "StartedAt" => @started_at}

  defp rolled_back(back_state) do
    [
      task("t-old", "shutdown", "shutdown", "2026-12-17T19:40:00Z", nil),
      task("t-new", "failed", "shutdown", "2026-12-17T19:49:50Z", "task: non-zero exit (1)"),
      back(back_state)
    ]
  end

  defp back("running"), do: task("t-back", "running", "running", "2026-12-17T19:49:52Z", nil)

  # As seen on docker 27.5.1: once the restart policy gives up, the failed task is
  # shut down and nothing is left that Swarm means to run.
  defp back("failed"),
    do: task("t-back", "failed", "shutdown", "2026-12-17T19:49:52Z", "task: non-zero exit (3)")

  defp task(id, state, desired, created_at, err) do
    %{
      "ID" => id,
      "Slot" => 1,
      "CreatedAt" => created_at,
      "DesiredState" => desired,
      "Status" => %{"State" => state, "Err" => err}
    }
  end
end
