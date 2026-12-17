defmodule Homelab.Services.DockerEventListenerIntegrationTest do
  @moduledoc """
  `DockerEventListener` on a real daemon's event stream (`:integration`; see
  `Homelab.SwarmTestDaemon`): a container carrying a deployment's label moves that
  deployment's row and broadcasts the new status.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Docker.Client
  alias Homelab.Services.DockerEventListener
  alias Homelab.SwarmTestDaemon

  @image "alpine:3"

  setup :set_mox_global

  setup do
    # The listener runs in a process of its own and reads the app's client.
    SwarmTestDaemon.use!(global: true)
    SwarmTestDaemon.pull!(@image)
    Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())
    %{listener: start_listener!()}
  end

  defp start_listener! do
    assert {:ok, %{"NEventsListener" => before}} = Client.get("/info")

    pid = start_supervised!(DockerEventListener)

    # `init/1` continues to `:startup`, which sends `:connect` to the listener itself: the
    # first call returns with `:connect` queued ahead of the second, and the second
    # returns once the connect has run.
    _ = :sys.get_state(pid)
    assert %{connected: true} = :sys.get_state(pid)

    # The daemon answers `/events` before it subscribes the request to its events
    # (moby's `getEvents` flushes the 200, then calls `SubscribeToEvents`), so an event
    # emitted in between never reaches the listener. `NEventsListener` counts the
    # subscriptions.
    await_event_subscribers(before + 1)
    pid
  end

  defp await_event_subscribers(count) do
    case Client.get("/info") do
      {:ok, %{"NEventsListener" => ^count}} -> :ok
      {:ok, %{"NEventsListener" => fewer}} when fewer < count -> await_event_subscribers(count)
    end
  end

  defp labelled_container!(deployment, cmd) do
    SwarmTestDaemon.create_container!(
      "hiabtest-listener-#{System.unique_integer([:positive])}",
      %{
        "Image" => @image,
        "Labels" => %{
          "homelab.managed" => "true",
          "homelab.deployment_id" => to_string(deployment.id),
          "homelab.test" => "true"
        },
        "Cmd" => cmd
      }
    )
  end

  test "detects container start events" do
    deployment = insert(:deployment, status: :pending, external_id: nil)
    deployment_id = deployment.id
    id = labelled_container!(deployment, ["sh", "-c", "trap 'exit 0' TERM; sleep 100000 & wait"])

    assert {:ok, _} = Client.post("/containers/#{id}/start")

    assert_receive {:deployment_status, ^deployment_id, :deploying}, 5_000
    assert Deployments.get_deployment!(deployment_id).status == :deploying
  end

  test "a container exiting non-zero fails its deployment and severs its route", %{
    listener: listener
  } do
    test_pid = self()

    stub(Homelab.Mocks.Orchestrator, :unpublish, fn container_id, _network ->
      send(test_pid, {:unpublished, container_id})
      :ok
    end)

    deployment = insert(:deployment, status: :running, external_id: nil)
    deployment_id = deployment.id
    id = labelled_container!(deployment, ["sh", "-c", "exit 3"])
    # The row names its container, as once a deploy has returned.
    deployment |> change(external_id: id) |> Repo.update!()

    assert {:ok, _} = Client.post("/containers/#{id}/start")

    assert_receive {:deployment_status, ^deployment_id, :failed}, 5_000
    # The unpublish and the broadcast both come from the listener, in that order.
    assert_received {:unpublished, ^id}

    assert %{status: :failed, error_message: "Container exited with code 3"} =
             Deployments.get_deployment!(deployment_id)

    # The listener logs the failure after broadcasting it; let that write finish before
    # the test's sandbox goes away.
    _ = :sys.get_state(listener)
  end
end
