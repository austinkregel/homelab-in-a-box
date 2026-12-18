defmodule Homelab.Deployments.SwarmUnplacedTaskTest do
  @moduledoc """
  A Swarm redeploy whose new task no node can take.

  Swarm does not give up on such a task: it stays `pending` with `Err` "no suitable node
  (...)", swarmkit's scheduler queues it again, and the update stays `updating`
  (manager/scheduler/scheduler.go, noSuitableNode; seen for 120s on docker 27.5.1).
  Under stop-first the old task is already stopped. The deploy keeps waiting for Swarm's
  verdict, and while it waits its release step says why, as Swarm says it.

  The release runs the real `DockerSwarm` driver over `Homelab.SwarmDouble`.
  """

  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases, ReleaseStep}
  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.Repo
  alias Homelab.SwarmDouble

  setup :set_mox_global
  setup :verify_on_exit!

  @started_at "2026-12-17T20:51:58.109176385Z"
  @unplaced "no suitable node (scheduling constraints not satisfied on 1 node)"

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)

    # Swarm is the active orchestrator, so the deployment's service is its own and the
    # release does not ask whether it is stranded on one.
    Application.put_env(:homelab, :orchestrator, DockerSwarm)

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, Homelab.Mocks.Orchestrator)
      Application.delete_env(:homelab, :ingress_proxy_ensurer)
      Application.delete_env(:homelab, :await_health_interval_ms)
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

  test "the deploy step says why it waits while Swarm cannot place the task", %{app: app} do
    test_pid = self()
    Phoenix.PubSub.subscribe(Homelab.PubSub, Releases.topic(app.id))

    old =
      SwarmDouble.task("t-old", "shutdown", "shutdown", "2026-12-17T20:40:00Z",
        service: "svc-app"
      )

    pending =
      SwarmDouble.task("t-new", "pending", "running", "2026-12-17T20:51:58.2Z",
        err: @unplaced,
        service: "svc-app"
      )

    placed =
      SwarmDouble.task("t-new", "running", "running", "2026-12-17T20:51:58.2Z",
        service: "svc-app"
      )

    updating = %{
      "State" => "updating",
      "Message" => "update in progress",
      "StartedAt" => @started_at
    }

    SwarmDouble.start(
      service: %{"ID" => "svc-app", "Version" => %{"Index" => 5}, "Spec" => %{"Name" => "app"}},
      tasks: [
        SwarmDouble.task("t-old", "running", "running", "2026-12-17T20:40:00Z",
          service: "svc-app"
        )
      ],
      networks: :any,
      on_read: fn -> send(test_pid, {:deploy_step_note, deploy_step_note(app)}) end,
      frames: [
        SwarmDouble.frame(updating, [old, pending], ["t-new"]),
        SwarmDouble.frame(updating, [old, pending], ["t-new"]),
        SwarmDouble.frame(
          Map.merge(updating, %{"State" => "completed", "Message" => "update completed"}),
          [old, placed],
          ["t-new"]
        )
      ]
    )

    assert {:ok, release} = Deployments.reconverge_release(app)
    assert :ok = ReleaseRunner.run(release.id, owner: "t")

    assert_received {:deploy_step_note,
                     "Docker Swarm cannot place a task yet (t-new: " <>
                       @unplaced <>
                       "). " <>
                       "No task of this app is running until a node can take it."}

    assert_received {:release_updated, _}

    # Once Swarm placed it and the update completed, the note is gone.
    assert deploy_step_note(app) == nil
  end

  defp deploy_step_note(app) do
    Repo.one(
      from s in ReleaseStep,
        join: r in assoc(s, :release),
        where: r.deployment_id == ^app.id and s.type == :app_container,
        select: s.reason_message
    )
  end
end
