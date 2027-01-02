defmodule Homelab.Services.ReconcilerFollowContainersTest do
  @moduledoc """
  The row follows the container: an app reported stopped or failed is reported running
  again once its container has stayed up, whoever started it, and one whose container keeps
  exiting is reported failed once, with the reason.
  """
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Backups.Hold
  alias Homelab.Deployments
  alias Homelab.Deployments.Releases
  alias Homelab.Docker.PlainEngineClient
  alias Homelab.Infrastructure
  alias Homelab.Notifications.Notification
  alias Homelab.Repo
  alias Homelab.Services.ActivityLog
  alias Homelab.Services.Reconciler
  alias Homelab.StackDaemon

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)
    Application.delete_env(:homelab, :reconciler)
    {:ok, containers} = Agent.start_link(fn -> %{} end)

    Homelab.Mocks.Orchestrator
    |> stub(:publish, fn _id, _network -> :ok end)
    |> stub(:unpublish, fn _id, _network -> :ok end)
    |> stub(:list_services, fn ->
      {:ok, Agent.get(containers, fn all -> Enum.map(all, &listed/1) end)}
    end)
    |> stub(:get_service, fn id ->
      case Agent.get(containers, & &1[id]) do
        nil -> {:error, :not_found}
        container -> {:ok, inspected({id, container})}
      end
    end)

    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())
    start_supervised!({Reconciler, interval: :manual})
    # Past the pass it makes on its own when it starts.
    :ok = Reconciler.sync_now()
    %{containers: containers}
  end

  # What the daemon says of a container: `/containers/json` has its exit code while it is
  # down, and only the inspect when it started and how often it was restarted.
  defp listed({id, container}) do
    %{
      id: id,
      name: id,
      state: container.state,
      health: container.health,
      replicas: 1,
      image: "testapp:latest",
      labels: %{"homelab.managed" => "true"},
      exit_code: container.exit_code
    }
  end

  defp inspected({_id, container} = entry) do
    state = if container.state == :restarting, do: :running, else: container.state

    started_at =
      if container.state == :running,
        do: DateTime.add(DateTime.utc_now(), -container.up_s, :second)

    Map.merge(listed(entry), %{
      state: state,
      started_at: started_at,
      restarts: container.restarts
    })
  end

  # Puts `id` on the daemon: running for `up_s` seconds with no healthcheck, unless said.
  defp container!(containers, id, attrs) do
    container =
      Map.merge(
        %{state: :running, health: :none, up_s: 60, restarts: 0, exit_code: nil},
        Map.new(attrs)
      )

    Agent.update(containers, &Map.put(&1, id, container))
  end

  defp app!(attrs) do
    insert(
      :deployment,
      Keyword.merge(
        [
          tenant: insert(:tenant),
          app_template: insert(:app_template, exposure_mode: :public, health_check: %{}),
          external_id: "c1"
        ],
        attrs
      )
    )
  end

  defp sync!, do: :ok = Reconciler.sync_now()
  defp row(app), do: Deployments.get_deployment!(app.id)
  defp status(app), do: row(app).status
  defp alerts, do: Notification |> Repo.all() |> Enum.map(& &1.title)

  defp logged do
    receive do
      {:activity_event, event} -> [event | logged()]
    after
      0 -> []
    end
  end

  # Moves when the row last changed `seconds` into the past.
  defp backdate!(app, seconds) do
    row = row(app)

    row
    |> Ecto.Changeset.change(
      status_changed_at: DateTime.add(row.status_changed_at, -seconds, :second)
    )
    |> Repo.update!()
  end

  describe "an app reported down whose container is up again" do
    test "is reported running, without the error of the run before", %{containers: containers} do
      container!(containers, "c1", up_s: 30)
      container!(containers, "c2", up_s: 30, health: :healthy)
      crashed = app!(status: :failed, error_message: "Container exited with code 137")
      stopped = app!(status: :stopped, external_id: "c2")

      Phoenix.PubSub.subscribe(Homelab.PubSub, "deployments:status")
      sync!()

      assert %{status: :running, error_message: nil} = row(crashed)
      assert status(stopped) == :running

      for %{id: id} <- [crashed, stopped],
          do: assert_received({:deployment_status, ^id, :running})

      assert alerts() == []
    end

    test "is not, before it has stayed up for as long as a new one has to", %{
      containers: containers
    } do
      container!(containers, "c1", up_s: 5)
      app = app!(status: :failed)

      sync!()
      assert status(app) == :failed

      container!(containers, "c1", up_s: 15)
      sync!()
      assert status(app) == :running
    end

    test "is not while its healthcheck has not passed", %{containers: containers} do
      app = app!(status: :failed)

      for health <- [:starting, :unhealthy] do
        container!(containers, "c1", health: health)
        sync!()
        assert status(app) == :failed
      end
    end

    test "is left to the release that is driving it, and to the backup that stopped it", %{
      containers: containers
    } do
      container!(containers, "c1", [])
      container!(containers, "c2", [])
      driven = app!(status: :failed)
      {:ok, _release} = Releases.plan_release(driven, [%{type: :app_container}])
      held = app!(status: :stopped, external_id: "c2")
      {:ok, _hold} = Hold.acquire(held, :backup)

      sync!()

      assert status(driven) == :failed
      assert status(held) == :stopped
    end

    # A Stop removes the container, so the row names none. The one here stands for whatever
    # the daemon still has with the deployment's label.
    test "is not when the operator stopped it", %{containers: containers} do
      app = app!(status: :running)
      stub(Homelab.Mocks.Orchestrator, :undeploy, fn "c1" -> :ok end)
      {:ok, _} = Deployments.stop_deployment(app)
      container!(containers, "c1", [])

      sync!()

      assert %{status: :stopped, external_id: nil, stop_reason: :operator} = row(app)
    end
  end

  # Its network is the donor's of before, so it cannot be reached and has no network of its
  # own to reach out on, while its container says it is running.
  test "a container in a network namespace that is gone is not reported running", %{
    containers: containers
  } do
    container!(containers, "vpn-2", [])
    container!(containers, "c1", [])
    tenant = insert(:tenant)

    donor =
      app!(tenant: tenant, status: :running, external_id: "vpn-2", domain: nil)

    child =
      app!(
        tenant: tenant,
        status: :failed,
        network_parent_id: donor.id,
        netns_parent_external_id: "vpn-1"
      )

    {:ok, release} = Releases.plan_release(donor, [%{type: :app_container}])
    {:ok, _} = Releases.transition_release(release, :failed, [:planning])

    sync!()

    assert status(child) == :failed
  end

  describe "a container that keeps exiting" do
    # What a pass finds of an app that Docker starts again and again, at each of `restarts`.
    defp loop!(containers, restarts, exit_code) do
      for count <- restarts do
        container!(containers, "c1", state: :restarting, restarts: count, exit_code: exit_code)
        sync!()
      end
    end

    test "is reported failed once, with what it exits with", %{containers: containers} do
      app = app!(status: :running)

      for restarts <- 1..9 do
        loop!(containers, [restarts], 3)

        # Caught between two exits.
        container!(containers, "c1", up_s: 1, restarts: restarts)
        sync!()
      end

      assert %{status: :failed, error_message: error} = row(app)
      assert error =~ "keeps exiting with code 3"
      assert alerts() == ["Container keeps exiting"]
      assert [%{level: :error}] = logged()
    end

    # The event listener marks the row failed on the first exit with an error.
    test "is told once when its first exit is on the row, and the row has the last code", %{
      containers: containers
    } do
      app = app!(status: :failed, error_message: "Container exited with code 3")

      loop!(containers, 1..20, 3)
      assert row(app).error_message =~ "keeps exiting with code 3"
      loop!(containers, 21..40, 137)

      assert %{status: :failed, error_message: error} = row(app)
      assert error =~ "keeps exiting with code 137"
      assert alerts() == ["Container keeps exiting"]
    end

    # The daemon says what a container exited with only while it waits to start it again.
    test "is reported between two exits too, and gets its exit code once it is known", %{
      containers: containers
    } do
      app = app!(status: :stopped)

      for restarts <- 0..4 do
        container!(containers, "c1", up_s: 1, restarts: restarts)
        sync!()
      end

      assert %{status: :failed, error_message: "The container keeps exiting, and" <> _} = row(app)

      loop!(containers, [5], 3)
      assert row(app).error_message =~ "keeps exiting with code 3"
      assert alerts() == ["Container keeps exiting"]
    end

    # It is still on the network the apps shared, and the app it may have a name of in a file
    # is not.
    test "is told what may be the cause once an app of another space has moved", %{
      containers: containers
    } do
      insert(:deployment,
        tenant: insert(:tenant),
        app_template: insert(:app_template, exposure_mode: :public),
        domain: "web.example.com",
        external_id: "moved"
      )

      on_shared_network!("c1")
      app = app!(status: :running)
      loop!(containers, 1..6, 3)

      hint = "An app in another space can no longer be reached by name once it has moved"
      assert row(app).error_message =~ "keeps exiting with code 3"
      assert row(app).error_message =~ hint
      assert [%{body: body}] = Repo.all(Notification)
      assert body =~ hint

      # Both follow what it exits with, and the error goes once it is up.
      loop!(containers, [7], 137)
      assert row(app).error_message =~ "keeps exiting with code 137"
      assert row(app).error_message =~ hint
      assert alerts() == ["Container keeps exiting"]

      container!(containers, "c1", up_s: 11, restarts: 8)
      sync!()
      assert %{status: :running, error_message: nil} = row(app)
    end

    defp on_shared_network!(id) do
      StackDaemon.put_env(:docker_client, Homelab.Mocks.DockerClient)
      shared = Infrastructure.internal_network()

      stub(Homelab.Mocks.DockerClient, :get, fn path, opts ->
        case path do
          "/containers/json?" <> _ ->
            {:ok,
             [
               %{
                 "Id" => id,
                 "Names" => ["/#{id}"],
                 "State" => "running",
                 "Labels" => %{"homelab.managed" => "true"},
                 "NetworkSettings" => %{"Networks" => %{shared => %{}}}
               }
             ]}

          "/containers/" <> ^id <> "/json" ->
            {:ok, %{}}

          _other ->
            PlainEngineClient.get(path, opts)
        end
      end)
    end

    test "keeps the reason a failed deploy left on its row", %{containers: containers} do
      app = app!(status: :failed, error_message: "Deploy timed out")

      loop!(containers, 0..10, 3)

      assert %{status: :failed, error_message: "Deploy timed out"} = row(app)
      assert alerts() == []
    end

    test "is not, for the few restarts an app may need to come up", %{containers: containers} do
      app = app!(status: :running)

      loop!(containers, 1..3, 1)

      assert status(app) == :running
      assert alerts() == []
    end

    # The daemon counts from when someone last started the container.
    test "is not one that restarts itself now and then", %{containers: containers} do
      app = app!(status: :running)

      for restarts <- 1..12 do
        Deployments.transition_status(row(app), :stopped, [:running])
        container!(containers, "c1", up_s: 3, restarts: restarts)
        sync!()
        assert status(app) == :stopped

        container!(containers, "c1", up_s: 86_000, restarts: restarts)
        sync!()
        assert status(app) == :running
      end

      assert alerts() == []
    end

    test "is not one HIAB first looks at after many restarts", %{containers: containers} do
      app = app!(status: :stopped)
      container!(containers, "c1", up_s: 3, restarts: 40)

      sync!()

      assert status(app) == :stopped
      assert alerts() == []
    end

    # The event listener writes `:stopped` for an exit with code 0.
    test "without an error is told apart, because it may be meant to finish", %{
      containers: containers
    } do
      app = app!(status: :stopped)

      loop!(containers, 1..9, 0)

      assert %{status: :failed, error_message: error} = row(app)
      assert error =~ "keeps exiting without an error"
      assert error =~ "Never or On failure"
      assert alerts() == ["Container keeps exiting"]
    end

    test "is reported running again once it stays up", %{containers: containers} do
      app = app!(status: :running)
      loop!(containers, 1..5, 1)
      assert status(app) == :failed

      container!(containers, "c1", up_s: 11, restarts: 6)
      sync!()
      assert %{status: :running, error_message: nil} = row(app)
    end

    # What an app that crashes a minute after every start does to its row: the listener marks
    # it failed on each crash.
    test "a minute after every start does not go up and down for as long as it does", %{
      containers: containers
    } do
      app = app!(status: :failed)

      ups =
        for restarts <- 1..20 do
          container!(containers, "c1", up_s: 60, restarts: restarts)
          sync!()
          up? = status(app) == :running

          {_, _} =
            Deployments.transition_status(row(app), :failed, [:running],
              error: "Container exited with code 1"
            )

          up?
        end

      # A window of 10, 20 and 40 s is met by a minute's run, and 80 s is not.
      assert Enum.count(ups, & &1) == 3
      assert Enum.take(ups, 3) == [true, true, true]

      container!(containers, "c1", up_s: 90, restarts: 21)
      sync!()
      assert status(app) == :running
    end

    # One that runs for 25 s every time is reported up again in between.
    test "is told once, however often it is reported up in between", %{containers: containers} do
      app = app!(status: :running)

      crash! = fn ->
        Deployments.transition_status(row(app), :failed, [:running],
          error: "Container exited with code 3"
        )
      end

      crash!.()
      loop!(containers, 1..5, 3)
      assert alerts() == ["Container keeps exiting"]

      # Reported up after 10 s, and after 20 s the next time.
      for restarts <- [6, 16] do
        container!(containers, "c1", up_s: 25, restarts: restarts)
        sync!()
        assert status(app) == :running

        crash!.()
        loop!(containers, (restarts + 1)..(restarts + 9), 3)
        assert row(app).error_message =~ "keeps exiting with code 3"
      end

      assert alerts() == ["Container keeps exiting"]

      # Someone starts it, and it does the same.
      container!(containers, "c1", up_s: 15, restarts: 0)
      sync!()
      assert status(app) == :running
      crash!.()
      loop!(containers, 1..5, 3)

      assert length(alerts()) == 2
    end

    test "long after it came back is a new failure, not a relapse", %{containers: containers} do
      app = app!(status: :failed)
      container!(containers, "c1", up_s: 15, restarts: 1)
      sync!()
      assert status(app) == :running

      # Up for hours before the next crash.
      {:ok, _} = Deployments.transition_status(row(app), :failed, [:running])
      backdate!(app, -7_200)

      container!(containers, "c1", up_s: 15, restarts: 2)
      sync!()
      assert status(app) == :running
    end

    test "is judged afresh once someone starts it", %{containers: containers} do
      app = app!(status: :failed)

      for restarts <- 1..3 do
        container!(containers, "c1", up_s: 60, restarts: restarts)
        sync!()
        Deployments.transition_status(row(app), :failed, [:running])
      end

      container!(containers, "c1", up_s: 15, restarts: 0)
      sync!()
      assert status(app) == :running
    end
  end
end
