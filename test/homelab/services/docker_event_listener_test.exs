defmodule Homelab.Services.DockerEventListenerTest do
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Backups.Hold
  alias Homelab.Deployments
  alias Homelab.Deployments.Releases
  alias Homelab.Docker.PlainEngineClient
  alias Homelab.Services.{ActivityLog, DockerEventListener}
  alias Homelab.Test.DeployedLabels

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  # --- Helpers for driving the GenServer's stream path without a Docker daemon ---
  #
  # The listener's data path is entirely private (`split_lines`,
  # `handle_docker_event`, `parse_exit_code`, `apply_event`). The only seam that
  # reaches it without editing lib/ is `handle_info/2`: once `state.stream_resp`
  # is a `%Req.Response{}`, every inbound message is fed to `Req.parse_message/2`,
  # which simply invokes the response's `stream_fun`. So we hand the listener a
  # synthetic async response whose `stream_fun` echoes back the chunk list we
  # embed in the message — letting us push real NDJSON bytes through the genuine
  # buffer/parse/route/apply pipeline.

  # A %Req.Response{} whose stream_fun turns `{:fake_chunks, chunks}` messages
  # into `{:ok, chunks}` (exactly the contract `handle_info/2` expects).
  defp fake_stream_resp do
    ref = make_ref()

    %Req.Response{
      status: 200,
      headers: %{},
      body: %Req.Response.Async{
        pid: self(),
        ref: ref,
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

  # Boots a listener whose `:connect` stores our synthetic stream response, then
  # waits until it is actually connected so subsequent chunk messages take the
  # data path.
  defp start_connected_listener do
    # The listener's `:connect` runs in the GenServer's OWN process, so a
    # test-process `Process.put(:docker_client, ...)` can't reach it. Instead we
    # pass the mock as a start option; the listener sets it in its own process
    # dict during init (a no-op in production). This mutates NO global state, so
    # it can't race concurrent tests. `set_mox_global` lets the GenServer process
    # call the mock's expectations.
    stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, []} end)
    stub(Homelab.Mocks.Orchestrator, :publish, fn _, _ -> :ok end)
    stub(Homelab.Mocks.Orchestrator, :unpublish, fn _, _ -> :ok end)
    stub(Homelab.Mocks.Orchestrator, :get_service, fn _ -> {:ok, %{state: :stopped}} end)

    resp = fake_stream_resp()
    stub(Homelab.Mocks.DockerClient, :stream_events, fn _filters, _opts -> {:ok, resp} end)
    stub(Homelab.Mocks.DockerClient, :get, &PlainEngineClient.get/2)

    pid = start_supervised!({DockerEventListener, [docker_client: Homelab.Mocks.DockerClient]})

    wait_until_connected(pid)
    pid
  end

  # `init/1` continues to `:startup`, which sends `:connect` to the listener itself. A
  # continue runs before the process takes any message, so the first `:sys.get_state/1`
  # returns with `:connect` already in the mailbox ahead of the second; that one returns
  # once the connect has run.
  defp wait_until_connected(pid) do
    _ = :sys.get_state(pid)

    assert %{connected: true, stream_resp: %Req.Response{}} = :sys.get_state(pid)
    :ok
  end

  # Pushes one or more NDJSON-encoded events through the stream as a single data chunk.
  defp push_events(pid, events) do
    data = events |> Enum.map(&Jason.encode!/1) |> Enum.map(&(&1 <> "\n")) |> Enum.join()
    push_chunks(pid, [{:data, data}])
  end

  defp push_chunks(pid, chunks) do
    send(pid, {:fake_chunks, chunks})
    # Round-trip through the GenServer so the chunk is fully processed before we assert.
    _ = :sys.get_state(pid)
    :ok
  end

  # An event from the container the deployment's row names, as the daemon sends it: the
  # container's id in `Actor.ID` and its labels among the attributes.
  defp container_event(action, deployment_id, extra_attrs \\ %{}) do
    event_from(row_container(deployment_id), action, deployment_id, extra_attrs)
  end

  defp event_from(container_id, action, deployment_id, extra_attrs \\ %{}) do
    %{
      "Type" => "container",
      "Action" => action,
      "Actor" => %{
        "ID" => container_id,
        "Attributes" =>
          Map.merge(%{"homelab.deployment_id" => to_string(deployment_id)}, extra_attrs)
      }
    }
  end

  defp row_container(deployment_id) when is_integer(deployment_id) do
    case Deployments.get_deployment(deployment_id) do
      {:ok, deployment} -> deployment.external_id
      {:error, :not_found} -> nil
    end
  end

  defp row_container(_deployment_id), do: nil

  defp insert_deployment(status, exposure_mode \\ :sso_protected) do
    # `external_id` is required for publish/unpublish to do anything: they attach and
    # detach the CONTAINER from the ingress network now, rather than connecting Traefik
    # to a per-deployment network nothing was ever on. A deployment receiving Docker
    # health events has a container by definition.
    insert(:deployment,
      app_template: insert(:app_template, exposure_mode: exposure_mode),
      status: status,
      domain: "app.tenant.homelab.local",
      external_id: "container-#{System.unique_integer([:positive])}"
    )
  end

  # Reports every publish and unpublish to the test.
  defp record_routes do
    test_pid = self()

    Homelab.Mocks.Orchestrator
    |> stub(:publish, fn id, _network ->
      send(test_pid, {:published, id})
      :ok
    end)
    |> stub(:unpublish, fn id, _network ->
      send(test_pid, {:unpublished, id})
      :ok
    end)
  end

  defp reload_status(id) do
    {:ok, d} = Deployments.get_deployment(id)
    d.status
  end

  describe "an app stopped for a backup" do
    defp at(event, %DateTime{} = time),
      do: Map.put(event, "timeNano", DateTime.to_unix(time, :nanosecond))

    test "is not marked down by its container stopping, even when told of it afterwards" do
      deployment = insert_deployment(:running)
      stub(Homelab.Mocks.Orchestrator, :pause_record, fn _ -> {:error, :not_found} end)
      pid = start_connected_listener()

      {:ok, hold} = Hold.acquire(deployment, :backup)
      stopped = DateTime.utc_now()

      push_events(pid, [
        at(container_event("die", deployment.id, %{"exitCode" => "137"}), stopped)
      ])

      assert reload_status(deployment.id) == :running

      {:ok, []} = Hold.release(hold)

      push_events(pid, [
        at(container_event("die", deployment.id, %{"exitCode" => "137"}), stopped)
      ])

      assert reload_status(deployment.id) == :running

      # One that came after the backup is the app's own.
      push_events(pid, [
        at(container_event("die", deployment.id, %{"exitCode" => "137"}), DateTime.utc_now())
      ])

      assert reload_status(deployment.id) == :failed
    end
  end

  describe "topic/0" do
    test "returns the PubSub topic" do
      assert DockerEventListener.topic() == "deployments:status"
    end
  end

  describe "startup" do
    test "starts cleanly without a Reconciler running" do
      # The listener nudges the Reconciler on connect; when none is running that
      # nudge is a safe no-op and the listener must not crash. Convergence itself
      # is exercised in Homelab.Services.ReconcilerTest.
      refute Process.whereis(Homelab.Services.Reconciler)

      # Returns once the connect, and with it the nudge, has run.
      pid = start_connected_listener()
      ref = Process.monitor(pid)

      _ = :sys.get_state(pid)
      refute_received {:DOWN, ^ref, :process, ^pid, _}
    end
  end

  # These listeners use the test config's client, which has no daemon: the startup
  # `:connect` fails and schedules a reconnect. A message sent right after start is
  # queued behind that `:connect`, so one `:sys.get_state/1` returns once both have run.
  describe "handle_info for Docker events" do
    test "handles unknown messages gracefully" do
      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, []} end)

      pid = start_supervised!({DockerEventListener, []})
      ref = Process.monitor(pid)
      send(pid, {:unexpected_message, "test"})

      _ = :sys.get_state(pid)
      refute_received {:DOWN, ^ref, :process, ^pid, _}
    end

    test "handles reconnect scheduling" do
      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, []} end)

      pid = start_supervised!({DockerEventListener, []})
      ref = Process.monitor(pid)
      send(pid, :reconnect)

      # `:reconnect` sends `:connect`, which is queued behind the first call; the second
      # returns once that connect has run and failed too. (The reconnect the first
      # failure scheduled, 2s later, may add one more.)
      _ = :sys.get_state(pid)
      assert %{connected: false, reconnect_attempts: attempts} = :sys.get_state(pid)
      assert attempts >= 2
      refute_received {:DOWN, ^ref, :process, ^pid, _}
    end

    test "handles stream done message" do
      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, []} end)

      pid = start_supervised!({DockerEventListener, []})
      ref = Process.monitor(pid)
      ref_stream = make_ref()
      send(pid, {ref_stream, :done})

      _ = :sys.get_state(pid)
      refute_received {:DOWN, ^ref, :process, ^pid, _}
    end

    test "handles stream error message" do
      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, []} end)

      pid = start_supervised!({DockerEventListener, []})
      ref = Process.monitor(pid)
      ref_stream = make_ref()
      send(pid, {ref_stream, {:error, :timeout}})

      _ = :sys.get_state(pid)
      refute_received {:DOWN, ^ref, :process, ^pid, _}
    end
  end

  describe "split_lines via the stream buffer" do
    test "splits complete newline-delimited events and retains a partial line" do
      pid = start_connected_listener()
      d = insert_deployment(:pending)

      Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())

      # Two complete events plus a dangling partial (no trailing newline). The
      # partial must be buffered and NOT routed yet.
      complete = container_event("start", d.id)
      partial = container_event("health_status: healthy", d.id)

      data =
        Jason.encode!(complete) <>
          "\n" <> Jason.encode!(complete) <> "\n" <> String.slice(Jason.encode!(partial), 0..10)

      push_chunks(pid, [{:data, data}])

      # The completed "start" event was applied (pending -> deploying); the
      # partial healthy event has NOT been applied yet.
      assert reload_status(d.id) == :deploying
      assert_received {:deployment_status, _, :deploying}
      refute_received {:deployment_status, _, :running}

      # The buffer retains exactly the partial fragment.
      assert :sys.get_state(pid).buffer == String.slice(Jason.encode!(partial), 0..10)
    end

    test "a partial line completed by a later chunk is then routed" do
      pid = start_connected_listener()
      d = insert_deployment(:pending)

      Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())

      json = Jason.encode!(container_event("start", d.id))
      {first, second} = String.split_at(json, 12)

      # First chunk: no newline yet -> nothing routed, whole thing buffered.
      push_chunks(pid, [{:data, first}])
      assert reload_status(d.id) == :pending
      assert :sys.get_state(pid).buffer == first

      # Second chunk completes the line.
      push_chunks(pid, [{:data, second <> "\n"}])
      assert reload_status(d.id) == :deploying
      assert :sys.get_state(pid).buffer == ""
      assert_received {:deployment_status, _, :deploying}
    end

    test "skips blank and malformed lines without crashing" do
      pid = start_connected_listener()
      d = insert_deployment(:pending)

      good = Jason.encode!(container_event("start", d.id))
      data = "\n   \nnot json at all\n" <> good <> "\n"

      push_chunks(pid, [{:data, data}])

      assert reload_status(d.id) == :deploying
      assert Process.alive?(pid)
    end
  end

  describe "handle_docker_event routing" do
    test "ignores non-container event types" do
      pid = start_connected_listener()
      d = insert_deployment(:pending)

      push_events(pid, [
        %{
          "Type" => "network",
          "Action" => "start",
          "Actor" => %{"Attributes" => %{"homelab.deployment_id" => to_string(d.id)}}
        }
      ])

      assert reload_status(d.id) == :pending
    end

    test "ignores container events with no homelab.deployment_id attribute" do
      pid = start_connected_listener()
      d = insert_deployment(:pending)

      push_events(pid, [
        %{"Type" => "container", "Action" => "start", "Actor" => %{"Attributes" => %{}}}
      ])

      assert reload_status(d.id) == :pending
    end

    test "ignores a non-integer deployment_id attribute" do
      pid = start_connected_listener()
      d = insert_deployment(:pending)

      push_events(pid, [container_event("start", "not-a-number")])

      assert reload_status(d.id) == :pending
      assert Process.alive?(pid)
    end

    test "ignores an event for a deployment_id that does not exist" do
      pid = start_connected_listener()
      # Far-future id that no row uses.
      push_events(pid, [container_event("start", 999_999_999)])
      assert Process.alive?(pid)
    end
  end

  describe "apply_event lifecycle transitions" do
    test "start: pending -> deploying and broadcasts :deploying" do
      pid = start_connected_listener()
      d = insert_deployment(:pending)
      Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())

      push_events(pid, [container_event("start", d.id)])

      assert reload_status(d.id) == :deploying
      assert_receive {:deployment_status, id, :deploying}
      assert id == d.id
    end

    test "start: is a no-op for a deployment not in :pending" do
      pid = start_connected_listener()
      d = insert_deployment(:running)

      push_events(pid, [container_event("start", d.id)])

      # The guard only allows pending -> deploying.
      assert reload_status(d.id) == :running
    end

    test "health_status: healthy -> running, publishes, and broadcasts :running" do
      pid = start_connected_listener()
      d = insert_deployment(:deploying, :public)
      Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())

      test_pid = self()

      expect(Homelab.Mocks.Orchestrator, :publish, fn _network, _ ->
        send(test_pid, :published)
        :ok
      end)

      push_events(pid, [container_event("health_status: healthy", d.id)])

      assert reload_status(d.id) == :running
      assert_receive {:deployment_status, _, :running}
      assert_receive :published
    end

    test "health_status: healthy from :pending also transitions to :running" do
      pid = start_connected_listener()
      d = insert_deployment(:pending)

      push_events(pid, [container_event("health_status: healthy", d.id)])

      assert reload_status(d.id) == :running
    end

    # A container keeps the labels it was created with, so one that ran before the access
    # mode was changed has no guard for the new mode until it is deployed again.
    test "health_status: healthy publishes only a container guarded as its access mode says" do
      pid = start_connected_listener()
      record_routes()
      Homelab.Settings.set("forward_auth_address", "http://authelia:9091/api/verify")

      for mode <- ["sso_protected", "private"] do
        d = insert_deployment(:deploying, :public)
        open = DeployedLabels.of(d)
        {:ok, d} = Deployments.update_deployment(d, %{exposure_mode_override: mode})

        push_events(pid, [container_event("health_status: healthy", d.id, open)])
        assert reload_status(d.id) == :running
        refute_received {:published, _}

        push_events(pid, [
          container_event("health_status: healthy", d.id, DeployedLabels.of(d))
        ])

        assert_received {:published, _}
      end
    end

    test "health_status: unhealthy -> deploying, and the container stays on its network" do
      pid = start_connected_listener()
      d = insert_deployment(:running)
      Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())
      record_routes()

      push_events(pid, [container_event("health_status: unhealthy", d.id)])

      assert reload_status(d.id) == :deploying
      assert_receive {:deployment_status, _, :deploying}
      refute_received {:unpublished, _}
    end

    # Traefik asks Docker for a container's address on these very events. One taken off the
    # network here and put back later has no working route until some other container's event.
    test "a container that is killed, dies or stops stays on its network" do
      pid = start_connected_listener()
      record_routes()

      for exit_code <- ["0", "137"] do
        d = insert_deployment(:running)

        push_events(pid, [
          container_event("kill", d.id, %{"signal" => "15"}),
          container_event("die", d.id, %{"exitCode" => exit_code}),
          container_event("stop", d.id)
        ])

        refute reload_status(d.id) == :running
      end

      refute_received {:unpublished, _}
    end

    test "an app already reported down is not reported unhealthy on top of it" do
      pid = start_connected_listener()
      Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())
      d = insert_deployment(:failed)

      push_events(pid, [container_event("health_status: unhealthy", d.id)])

      assert reload_status(d.id) == :failed
      refute_received {:activity_event, _}
    end

    # A gluetun donor reports unhealthy for as long as the tunnel takes to come up. Its
    # ingress endpoint is its children's only address and is only ever established at
    # container-create time, so severing it here is an outage nothing can undo.
    test "health_status: unhealthy leaves a netns donor attached to ingress" do
      pid = start_connected_listener()
      test_pid = self()

      stub(Homelab.Mocks.Orchestrator, :unpublish, fn container_id, _network ->
        send(test_pid, {:unpublished, container_id})
        :ok
      end)

      tenant = insert(:tenant)

      donor =
        insert(:deployment,
          tenant: tenant,
          app_template: insert(:app_template, name: "Gluetun", slug: "gluetun", ports: []),
          domain: nil,
          status: :running,
          external_id: "gluetun-1"
        )

      insert(:deployment,
        tenant: tenant,
        app_template: insert(:app_template, slug: "sonarr", exposure_mode: :public),
        domain: "sonarr.example.com",
        network_parent_id: donor.id,
        status: :running,
        external_id: "sonarr-1"
      )

      push_events(pid, [container_event("health_status: unhealthy", donor.id)])

      # Still demoted, so the route is re-evaluated once it recovers.
      assert reload_status(donor.id) == :deploying
      refute_received {:unpublished, "gluetun-1"}
    end

    test "die with exit code 0 -> stopped" do
      pid = start_connected_listener()
      d = insert_deployment(:running)
      Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())

      push_events(pid, [container_event("die", d.id, %{"exitCode" => "0"})])

      assert reload_status(d.id) == :stopped
      assert_receive {:deployment_status, _, :stopped}
    end

    test "die with a non-zero exit code -> failed and records the error" do
      pid = start_connected_listener()
      d = insert_deployment(:running)
      Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())

      push_events(pid, [container_event("die", d.id, %{"exitCode" => "137"})])

      assert reload_status(d.id) == :failed
      assert_receive {:deployment_status, _, :failed}

      {:ok, reloaded} = Deployments.get_deployment(d.id)
      assert reloaded.error_message =~ "137"
    end

    test "die is a no-op when already stopped" do
      pid = start_connected_listener()
      d = insert_deployment(:stopped)

      push_events(pid, [container_event("die", d.id, %{"exitCode" => "1"})])

      assert reload_status(d.id) == :stopped
    end

    test "die with a missing exitCode is treated as non-zero (failed)" do
      pid = start_connected_listener()
      d = insert_deployment(:running)

      # No exitCode attribute -> parse_exit_code(nil) == 1 -> failed.
      push_events(pid, [container_event("die", d.id)])

      assert reload_status(d.id) == :failed
    end

    test "die with an integer exitCode of 0 -> stopped" do
      pid = start_connected_listener()
      d = insert_deployment(:running)

      # Docker normally sends strings, but parse_exit_code/1 also accepts ints.
      push_events(pid, [container_event("die", d.id, %{"exitCode" => 0})])

      assert reload_status(d.id) == :stopped
    end

    test "die with an unparseable exitCode string -> failed (defaults to 1)" do
      pid = start_connected_listener()
      d = insert_deployment(:running)

      push_events(pid, [container_event("die", d.id, %{"exitCode" => "nonsense"})])

      assert reload_status(d.id) == :failed
    end

    test "stop -> stopped" do
      pid = start_connected_listener()
      d = insert_deployment(:running)
      Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())

      push_events(pid, [container_event("stop", d.id)])

      assert reload_status(d.id) == :stopped
      assert_receive {:deployment_status, _, :stopped}
    end

    test "kill -> stopped" do
      pid = start_connected_listener()
      d = insert_deployment(:running)
      Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())

      push_events(pid, [container_event("kill", d.id)])

      assert reload_status(d.id) == :stopped
      assert_receive {:deployment_status, _, :stopped}
    end

    test "an unhandled action is a no-op" do
      pid = start_connected_listener()
      d = insert_deployment(:running)

      push_events(pid, [container_event("pause", d.id)])

      assert reload_status(d.id) == :running
    end
  end

  describe "stream control chunks" do
    test "a :done chunk schedules a reconnect and clears the stream" do
      pid = start_connected_listener()

      push_chunks(pid, [:done])

      state = :sys.get_state(pid)
      assert state.stream_resp == nil
      refute state.connected
      assert Process.alive?(pid)
    end

    test "an {:error, reason} chunk schedules a reconnect and clears the stream" do
      pid = start_connected_listener()

      push_chunks(pid, [{:error, :closed}])

      state = :sys.get_state(pid)
      assert state.stream_resp == nil
      refute state.connected
      assert Process.alive?(pid)
    end

    test "a :trailers chunk is ignored and the stream keeps running" do
      pid = start_connected_listener()
      d = insert_deployment(:pending)

      # Trailers interleaved with a real data event: the data still routes.
      push_chunks(pid, [
        {:trailers, %{"x" => "y"}},
        {:data, Jason.encode!(container_event("start", d.id)) <> "\n"}
      ])

      assert reload_status(d.id) == :deploying
      assert :sys.get_state(pid).connected
    end
  end

  # While DockerEngine replaces a container, two containers carry the deployment's label:
  # the previous one, which the row names, and the new one. A new one that fails is
  # removed, and its kill, die and stop are not the deployment going down.
  describe "events from a container the row does not name" do
    setup do
      test_pid = self()
      pid = start_connected_listener()

      stub(Homelab.Mocks.Orchestrator, :unpublish, fn container_id, _network ->
        send(test_pid, {:unpublished, container_id})
        :ok
      end)

      %{listener: pid}
    end

    test "a hangup, which has a container read its files again, moves nothing", %{listener: pid} do
      d = insert_deployment(:running)

      push_events(pid, [event_from(d.external_id, "kill", d.id, %{"signal" => "1"})])

      assert reload_status(d.id) == :running
      refute_received {:unpublished, _}
    end

    test "a rejected replacement's removal leaves the row and its route alone", %{
      listener: pid
    } do
      d = insert_deployment(:running)

      push_events(pid, [
        event_from("rejected-new", "kill", d.id, %{"signal" => "9"}),
        event_from("rejected-new", "die", d.id, %{"exitCode" => "137"}),
        event_from("rejected-new", "stop", d.id),
        event_from("rejected-new", "health_status: unhealthy", d.id)
      ])

      assert reload_status(d.id) == :running
      refute_received {:unpublished, _}
    end

    test "the named container's own stop still marks the row stopped", %{listener: pid} do
      d = insert_deployment(:running)

      push_events(pid, [container_event("stop", d.id)])

      assert reload_status(d.id) == :stopped
    end

    # The container was started again since: a release that failed gave it back.
    test "the stop before the named container's last start leaves the row alone", %{
      listener: pid
    } do
      d = insert_deployment(:running)
      started = ~U[2026-05-01 12:00:05.000000Z]

      stub(Homelab.Mocks.Orchestrator, :get_service, fn _ ->
        {:ok, %{state: :running, started_at: started}}
      end)

      push_events(pid, [
        "stop" |> container_event(d.id) |> at(DateTime.add(started, -1, :second)),
        "die" |> container_event(d.id) |> at(DateTime.add(started, -1, :second))
      ])

      assert reload_status(d.id) == :running
      refute_received {:unpublished, _}

      push_events(pid, ["stop" |> container_event(d.id) |> at(DateTime.add(started, 1, :second))])
      assert reload_status(d.id) == :stopped
    end

    # Between the read of the row and the write, a release gives the deployment another
    # container.
    test "a stop is not written onto the container that took over meanwhile", %{listener: pid} do
      d = insert_deployment(:running)

      stub(Homelab.Mocks.Orchestrator, :get_service, fn _ ->
        Deployments.record_external_id(d, "replacement")
        {:ok, %{state: :stopped}}
      end)

      push_events(pid, [container_event("stop", d.id)])
      assert %{status: :running, external_id: "replacement"} = Deployments.get_deployment!(d.id)
    end

    # A release stops the previous container and starts it again when the new one fails.
    test "a container a release is replacing keeps its route network", %{listener: pid} do
      d = insert_deployment(:running)
      {:ok, release} = Releases.plan_release(d, [%{type: :app_container}])
      {:ok, _} = Releases.acquire_lease(release, "runner")

      push_events(pid, [
        container_event("kill", d.id),
        container_event("die", d.id, %{"exitCode" => "143"}),
        container_event("stop", d.id)
      ])

      assert reload_status(d.id) in [:stopped, :failed]
      refute_received {:unpublished, _}
    end

    test "a row that names no container yet takes events from its labelled container", %{
      listener: pid
    } do
      d = insert(:deployment, status: :pending, external_id: nil)

      push_events(pid, [event_from("first-container", "start", d.id)])

      assert reload_status(d.id) == :deploying
    end

    test "on Swarm, a task container's events apply to the service the row names", %{
      listener: pid
    } do
      d = insert(:deployment, status: :running, domain: nil, external_id: "service-1")

      push_events(pid, [
        event_from("task-container-1", "die", d.id, %{
          "exitCode" => "1",
          "com.docker.swarm.service.id" => "service-1"
        })
      ])

      assert reload_status(d.id) == :failed
    end

    test "on Swarm, another service's task container is ignored", %{listener: pid} do
      d = insert(:deployment, status: :running, domain: nil, external_id: "service-1")

      push_events(pid, [
        event_from("task-container-2", "die", d.id, %{
          "exitCode" => "1",
          "com.docker.swarm.service.id" => "service-2"
        })
      ])

      assert reload_status(d.id) == :running
    end
  end
end
