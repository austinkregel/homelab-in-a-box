defmodule Homelab.Orchestrators.DockerSwarmServiceUpdatesTest do
  @moduledoc """
  The Swarm service updates other than a deploy: publish, unpublish and restart. Each
  one replaces the service's task, stopping the running one first, and Swarm rolls it
  back if the new task fails. They return Swarm's verdict, as a deploy does.

  Also the reason a rolled-back deploy reports for a task Swarm stopped as unhealthy.

  The frames are the shapes docker 27.5.1 returned (see the PR for the dind runs).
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

  @started_at "2026-12-17T20:51:57.442888145Z"
  @before "2026-12-17T20:40:00.1Z"
  @during "2026-12-17T20:51:58.2Z"

  # Swarm stores a service's networks by ID, whatever name they were posted under.
  @networks %{"homelab-iab-internal" => "ingress-id"}

  defp service(networks, extra \\ %{}) do
    %{
      "ID" => "svc1",
      "Version" => %{"Index" => 40},
      "Spec" =>
        Map.merge(
          %{
            "Name" => "app",
            "TaskTemplate" => %{
              "ContainerSpec" => %{"Image" => "nginx:alpine"},
              "Networks" => Enum.map(networks, &%{"Target" => &1})
            }
          },
          extra
        )
    }
  end

  defp running, do: [SwarmDouble.task("t-old", "running", "running", @before)]

  defp status(state, message),
    do: %{"State" => state, "Message" => message, "StartedAt" => @started_at}

  defp completed, do: status("completed", "update completed")

  defp posted_networks(swarm) do
    for body <- SwarmDouble.posted(swarm),
        do: Enum.map(get_in(body, ["TaskTemplate", "Networks"]), & &1["Target"])
  end

  describe "publish/2 and unpublish/2" do
    test "publishing a service already attached by ID posts no update" do
      swarm =
        SwarmDouble.start(
          service: service(["app-net-id", "ingress-id"]),
          tasks: running(),
          networks: @networks
        )

      assert :ok = DockerSwarm.publish("svc1", "homelab-iab-internal")
      assert SwarmDouble.posted(swarm) == []
    end

    test "unpublishing detaches the network the service holds by ID" do
      swarm =
        SwarmDouble.start(
          service: service(["app-net-id", "ingress-id"]),
          tasks: running(),
          networks: @networks,
          frames: [
            SwarmDouble.frame(
              status("updating", "update in progress"),
              [SwarmDouble.task("t-new", "starting", "running", @during)],
              ["t-new"]
            ),
            SwarmDouble.frame(
              completed(),
              [SwarmDouble.task("t-new", "running", "running", @during)],
              ["t-new"]
            )
          ]
        )

      assert :ok = DockerSwarm.unpublish("svc1", "homelab-iab-internal")
      assert posted_networks(swarm) == [["app-net-id"]]
      assert SwarmDouble.frames_left(swarm) == []
    end

    test "publishing attaches the network by its ID" do
      swarm =
        SwarmDouble.start(service: service(["app-net-id"]), tasks: running(), networks: @networks)

      assert :ok = DockerSwarm.publish("svc1", "homelab-iab-internal")
      assert posted_networks(swarm) == [["app-net-id", "ingress-id"]]
    end

    # A service that was published while already attached carries the attachment twice.
    test "publishing a service attached twice folds the attachments into one" do
      swarm =
        SwarmDouble.start(
          service: service(["app-net-id", "ingress-id", "ingress-id"]),
          tasks: running(),
          networks: @networks
        )

      assert :ok = DockerSwarm.publish("svc1", "homelab-iab-internal")
      assert posted_networks(swarm) == [["app-net-id", "ingress-id"]]
    end

    test "a publish Swarm rolls back fails with Swarm's reason" do
      SwarmDouble.start(
        service: service(["app-net-id"]),
        tasks: running(),
        networks: @networks,
        frames: [
          SwarmDouble.frame(
            status("rollback_completed", "rollback completed"),
            [
              SwarmDouble.task("t-old", "shutdown", "shutdown", @before),
              SwarmDouble.task("t-new", "failed", "shutdown", @during,
                err: "task: non-zero exit (3)"
              ),
              SwarmDouble.task("t-back", "running", "running", @during)
            ],
            ["t-old", "t-back"]
          )
        ]
      )

      assert {:error, {:ingress_update_failed, "svc1", {:update_rolled_back, "svc1", [reason]}}} =
               DockerSwarm.publish("svc1", "homelab-iab-internal")

      assert reason =~ "t-new: failed: task: non-zero exit (3)"
    end

    test "unpublishing from a network that does not exist changes nothing" do
      swarm = SwarmDouble.start(service: service(["app-net-id"]), tasks: running())

      assert :ok = DockerSwarm.unpublish("svc1", "homelab-iab-internal")
      assert SwarmDouble.posted(swarm) == []
    end

    test "publishing to a network that does not exist fails naming it" do
      SwarmDouble.start(service: service(["app-net-id"]), tasks: running())

      assert {:error,
              {:ingress_update_failed, "svc1", {:network_not_found, "homelab-iab-internal"}}} =
               DockerSwarm.publish("svc1", "homelab-iab-internal")
    end
  end

  describe "restart/1" do
    test "returns only once Swarm reports the update completed" do
      swarm =
        SwarmDouble.start(
          service: service(["app-net-id"]),
          tasks: running(),
          frames: [
            SwarmDouble.frame(nil, running(), []),
            SwarmDouble.frame(
              status("updating", "update in progress"),
              [SwarmDouble.task("t-new", "starting", "running", @during)],
              ["t-new"]
            ),
            SwarmDouble.frame(
              completed(),
              [SwarmDouble.task("t-new", "running", "running", @during)],
              ["t-new"]
            )
          ]
        )

      assert :ok = DockerSwarm.restart("svc1")
      assert SwarmDouble.frames_left(swarm) == []
    end

    # As seen on dind: the restarted task cannot start on its data, Swarm rolls back,
    # the previous spec cannot start either, and Swarm pauses the rollback.
    test "a restart whose rollback Swarm pauses fails, naming the state and message" do
      message = "update paused due to failure or early termination of task t-back"

      SwarmDouble.start(
        service: service(["app-net-id"]),
        tasks: running(),
        frames: [SwarmDouble.frame(status("rollback_paused", message), [], [])]
      )

      assert {:error, {:update_not_completed, "svc1", "rollback_paused", ^message}} =
               DockerSwarm.restart("svc1")
    end

    # A service created before stop-first and rollback keeps the settings it was created
    # with until an update brings it the current ones.
    test "brings a service created with start-first and pause onto stop-first and rollback" do
      swarm =
        SwarmDouble.start(
          service:
            service(["app-net-id"], %{
              "UpdateConfig" => %{
                "Order" => "start-first",
                "Parallelism" => 1,
                "FailureAction" => "pause"
              }
            }),
          tasks: running()
        )

      assert :ok = DockerSwarm.restart("svc1")
      assert [body] = SwarmDouble.posted(swarm)

      assert %{"Order" => "stop-first", "FailureAction" => "rollback", "Parallelism" => 1} =
               body["UpdateConfig"]

      assert %{"Order" => "stop-first", "FailureAction" => "pause"} = body["RollbackConfig"]
      assert get_in(body, ["TaskTemplate", "ForceUpdate"]) == 1
    end

    test "publish carries the current update settings too" do
      swarm =
        SwarmDouble.start(
          service: service(["app-net-id"], %{"UpdateConfig" => %{"Order" => "start-first"}}),
          tasks: running(),
          networks: @networks
        )

      assert :ok = DockerSwarm.publish("svc1", "homelab-iab-internal")
      assert [%{"UpdateConfig" => %{"Order" => "stop-first"}}] = SwarmDouble.posted(swarm)
    end
  end

  # On docker 27.5.1, an update whose healthcheck never passed, for an app that exits 0
  # on SIGTERM, was rolled back with the reason "complete: finished": the daemon's
  # executor attaches the health failure only to a non-zero exit. The container kept its
  # health record (FailingStreak 3, Status unhealthy).
  describe "the reason a rolled-back deploy reports" do
    defp rolled_back_unhealthy(containers) do
      SwarmDouble.start(
        service: service(["app-net-id"]),
        tasks: running(),
        networks: %{"app_net" => "app-net-id"},
        containers: containers,
        frames: [
          SwarmDouble.frame(
            status("rollback_completed", "rollback completed"),
            [
              SwarmDouble.task("t-old", "shutdown", "shutdown", @before),
              SwarmDouble.task("t-new", "complete", "shutdown", @during,
                message: "finished",
                container: "c-new"
              ),
              SwarmDouble.task("t-back", "running", "running", @during)
            ],
            ["t-old", "t-back"]
          )
        ]
      )
    end

    test "names the health failure of a task Swarm stopped as unhealthy" do
      rolled_back_unhealthy(%{
        "c-new" => %{
          "State" => %{
            "Status" => "exited",
            "ExitCode" => 0,
            "Health" => %{
              "Status" => "unhealthy",
              "FailingStreak" => 3,
              "Log" => [
                %{"ExitCode" => 1, "Output" => ""},
                %{"ExitCode" => 1, "Output" => "connection refused\n"}
              ]
            }
          }
        }
      })

      assert {:error, {:update_rolled_back, "svc1", [reason]}} = DockerSwarm.deploy(spec())

      assert reason ==
               "t-new: complete: finished; container unhealthy: 3 failed checks in a row, " <>
                 "the last exited 1: connection refused"
    end

    test "a completed task whose container was healthy is reported as Swarm reports it" do
      rolled_back_unhealthy(%{"c-new" => %{"State" => %{"Status" => "exited", "ExitCode" => 0}}})

      assert {:error, {:update_rolled_back, "svc1", ["t-new: complete: finished"]}} =
               DockerSwarm.deploy(spec())
    end

    test "says so when the container's health cannot be read" do
      rolled_back_unhealthy(%{})

      assert {:error, {:update_rolled_back, "svc1", [reason]}} = DockerSwarm.deploy(spec())
      assert reason =~ "t-new: complete: finished; health not readable: {:not_found"
    end
  end

  defp spec do
    %{
      service_name: "app",
      image: "nginx:alpine",
      image_source: :registry,
      env: %{},
      volumes: [],
      network: "app_net",
      ports: [],
      labels: %{"homelab.managed" => "true", "homelab.deployment_id" => "42"},
      replicas: 1,
      memory_limit: 0,
      cpu_limit: 0
    }
  end
end
