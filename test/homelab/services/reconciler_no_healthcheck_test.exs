defmodule Homelab.Services.ReconcilerNoHealthcheckTest do
  @moduledoc """
  An app that declares no healthcheck, or whose container reports none, at the
  reconciler's real thresholds.

  Passes are not evenly spaced: one also runs when a backup finishes, when HIAB starts and
  whenever it reconnects to Docker, so two can land seconds apart. Nothing about the app
  changes between them, so nothing may change in HIAB either: not its status, not its
  route, and no one is notified.
  """
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Notifications.Notification
  alias Homelab.Repo
  alias Homelab.Services.Reconciler

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)
    Application.delete_env(:homelab, :reconciler)
    test_pid = self()

    Homelab.Mocks.Orchestrator
    |> stub(:publish, fn _id, _network -> :ok end)
    |> stub(:unpublish, fn id, _network ->
      send(test_pid, {:unpublished, id})
      :ok
    end)

    :ok
  end

  defp report(health) do
    stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
      {:ok,
       [
         %{
           id: "c1",
           name: "c1",
           state: :running,
           health: health,
           replicas: 1,
           image: "testapp:latest",
           labels: %{"homelab.managed" => "true"}
         }
       ]}
    end)
  end

  defp deployment(status, health_check) do
    insert(:deployment,
      app_template: insert(:app_template, exposure_mode: :public, health_check: health_check),
      status: status,
      external_id: "c1",
      domain: "app.acme.test"
    )
  end

  defp status(deployment), do: Deployments.get_deployment!(deployment.id).status

  # Moves every timestamp on the row `seconds` into the past.
  defp advance_clock!(deployment, seconds) do
    ago = fn at -> DateTime.add(at, -seconds, :second) end
    row = Deployments.get_deployment!(deployment.id)

    row
    |> Ecto.Changeset.change(
      status_changed_at: ago.(row.status_changed_at),
      last_reconciled_at: row.last_reconciled_at && ago.(row.last_reconciled_at),
      updated_at: NaiveDateTime.add(row.updated_at, -seconds, :second)
    )
    |> Repo.update!()
  end

  for {name, health_check, health} <- [
        {"with no healthcheck", Macro.escape(%{}), :none},
        {"whose container does not report the declared healthcheck",
         Macro.escape(%{"path" => "/health"}), :none},
        {"with only its image's healthcheck, which passes", Macro.escape(%{}), :healthy}
      ] do
    test "a running app #{name} is left alone by passes that run close together" do
      app = deployment(:running, unquote(health_check))
      report(unquote(health))

      start_supervised!({Reconciler, interval: :manual})
      for _ <- 1..3, do: :ok = Reconciler.sync_now()

      assert status(app) == :running
      refute_received {:unpublished, "c1"}
      assert Repo.all(Notification) == []
    end
  end

  test "an app that is starting counts as running 10 s after it started, however many passes ran" do
    app = deployment(:deploying, %{})
    report(:none)

    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now()
    assert status(app) == :deploying

    advance_clock!(app, 6)
    :ok = Reconciler.sync_now()
    assert status(app) == :deploying

    advance_clock!(app, 6)
    :ok = Reconciler.sync_now()
    assert status(app) == :running
    assert Repo.all(Notification) == []
  end

  # Traefik leaves out a container that is not healthy, so its route is down meanwhile.
  test "a running app whose healthcheck fails is not running, and the admin is told once" do
    app = deployment(:running, %{"path" => "/health"})
    report(:unhealthy)

    start_supervised!({Reconciler, interval: :manual})
    for _ <- 1..3, do: :ok = Reconciler.sync_now()

    assert status(app) == :deploying
    refute_received {:unpublished, "c1"}
    assert [%{title: "Deployment no longer ready"}] = Repo.all(Notification)
  end
end
