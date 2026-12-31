defmodule Homelab.Services.DockerEventListenerSwarmRoutesTest do
  @moduledoc """
  A Swarm task container's events move the deployment's status and leave its route to
  the reconciler.

  On Swarm, attaching or detaching a service from a network is a service update. A task
  stops in the middle of every update a deploy makes; an update posted on that stop
  replaces the deploy's, and Swarm keeps the spec it replaced as the one to roll back
  to.

  Events are pushed through the listener's real stream path, as in
  `DockerEventListenerTest`.
  """

  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Services.DockerEventListener

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    test_pid = self()

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:ok, %{state: :stopped}} end)
    |> stub(:publish, fn id, _network ->
      send(test_pid, {:published, id})
      :ok
    end)
    |> stub(:unpublish, fn id, _network ->
      send(test_pid, {:unpublished, id})
      :ok
    end)

    resp = fake_stream_resp()
    stub(Homelab.Mocks.DockerClient, :stream_events, fn _filters, _opts -> {:ok, resp} end)

    pid = start_supervised!({DockerEventListener, [docker_client: Homelab.Mocks.DockerClient]})

    # `:connect` is sent from `handle_continue/2`; the second round trip is queued
    # behind it.
    _ = :sys.get_state(pid)
    %{stream_resp: %Req.Response{}} = :sys.get_state(pid)

    %{listener: pid}
  end

  defp routed_service(status) do
    insert(:deployment, status: status, domain: "app.tenant.homelab.local", external_id: "svc-1")
  end

  test "a task's stop marks the row stopped and leaves the route alone", %{listener: pid} do
    d = routed_service(:running)

    push_events(pid, [task_event("kill", d.id), task_event("stop", d.id)])

    assert status(d.id) == :stopped
    refute_received {:unpublished, _}
  end

  # Replacing a service's task stops the old one, whose events can be handled after the
  # new one is up and the release that replaced it has marked the row.
  test "a replaced task's stop leaves the row of a service that runs another", %{listener: pid} do
    d = routed_service(:running)
    runs(["task-2"])

    events =
      for {action, extra} <- [
            {"kill", %{}},
            {"die", %{"exitCode" => "143"}},
            {"stop", %{}},
            {"health_status: unhealthy", %{}}
          ],
          do: task_event(action, d.id, Map.put(extra, "com.docker.swarm.task.id", "task-1"))

    push_events(pid, events)

    assert status(d.id) == :running
  end

  # Swarm records the end of a task a little after its container ends.
  test "the stop of the task Swarm still lists as running marks the row stopped", %{
    listener: pid
  } do
    d = routed_service(:running)
    runs(["task-1"])

    push_events(pid, [task_event("kill", d.id, %{"com.docker.swarm.task.id" => "task-1"})])

    assert status(d.id) == :stopped
  end

  test "a stop marks the row when Swarm cannot say what the service runs", %{listener: pid} do
    d = routed_service(:running)
    stub(Homelab.Mocks.Orchestrator, :get_service, fn _id -> {:error, :timeout} end)

    push_events(pid, [task_event("kill", d.id, %{"com.docker.swarm.task.id" => "task-1"})])

    assert status(d.id) == :stopped
  end

  defp runs(tasks) do
    stub(Homelab.Mocks.Orchestrator, :get_service, fn "svc-1" ->
      {:ok, %{state: :running, runs: tasks}}
    end)
  end

  test "a task that exits non-zero marks the row failed and leaves the route alone", %{
    listener: pid
  } do
    d = routed_service(:running)

    push_events(pid, [task_event("die", d.id, %{"exitCode" => "1"})])

    assert status(d.id) == :failed
    refute_received {:unpublished, _}
  end

  test "a task gone unhealthy demotes the row and leaves the route alone", %{listener: pid} do
    d = routed_service(:running)

    push_events(pid, [task_event("health_status: unhealthy", d.id)])

    assert status(d.id) == :deploying
    refute_received {:unpublished, _}
  end

  test "a task gone healthy marks the row running without publishing", %{listener: pid} do
    d = routed_service(:deploying)

    push_events(pid, [task_event("health_status: healthy", d.id)])

    assert status(d.id) == :running
    refute_received {:published, _}
  end

  test "an Engine container's stop leaves the route alone too", %{listener: pid} do
    d =
      insert(:deployment,
        status: :running,
        domain: "app.tenant.homelab.local",
        external_id: "c-1"
      )

    push_events(pid, [
      %{
        "Type" => "container",
        "Action" => "stop",
        "Actor" => %{"ID" => "c-1", "Attributes" => %{"homelab.deployment_id" => "#{d.id}"}}
      }
    ])

    assert status(d.id) == :stopped
    refute_received {:unpublished, _}
  end

  # An event from one of the service's task containers, labelled as the daemon labels it.
  defp task_event(action, deployment_id, extra \\ %{}) do
    %{
      "Type" => "container",
      "Action" => action,
      "Actor" => %{
        "ID" => "task-container-1",
        "Attributes" =>
          Map.merge(
            %{
              "homelab.deployment_id" => to_string(deployment_id),
              "com.docker.swarm.service.id" => "svc-1"
            },
            extra
          )
      }
    }
  end

  defp status(id), do: Deployments.get_deployment!(id).status

  defp push_events(pid, events) do
    data = Enum.map_join(events, &(Jason.encode!(&1) <> "\n"))
    send(pid, {:fake_chunks, [{:data, data}]})
    _ = :sys.get_state(pid)
    :ok
  end

  # A %Req.Response{} whose stream_fun turns `{:fake_chunks, chunks}` into `{:ok, chunks}`.
  defp fake_stream_resp do
    %Req.Response{
      status: 200,
      headers: %{},
      body: %Req.Response.Async{
        pid: self(),
        ref: make_ref(),
        stream_fun: fn _ref, message ->
          case message do
            {:fake_chunks, chunks} -> {:ok, chunks}
            _ -> :unknown
          end
        end,
        cancel_fun: fn _ref -> :ok end
      }
    }
  end
end
