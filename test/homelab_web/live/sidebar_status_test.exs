defmodule HomelabWeb.SidebarStatusTest do
  @moduledoc """
  The sidebar's status line says what `Homelab.SystemStatus` found, and changes when the
  monitor broadcasts a new result.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Homelab.Services.SystemStatusMonitor
  alias Homelab.SystemStatus

  @services [
    {Homelab.Services.DockerEventListener, "Docker event listener"},
    {Homelab.Services.BackupScheduler, "Backup scheduler"},
    {Homelab.Services.CertManager, "Certificate manager"}
  ]

  defp status(overrides) do
    struct!(
      %SystemStatus{
        database: :ok,
        docker: :ok,
        services: for({module, label} <- @services, do: {module, label, :running})
      },
      overrides
    )
  end

  defp broadcast(view, status) do
    Phoenix.PubSub.broadcast(Homelab.PubSub, SystemStatus.topic(), {:system_status, status})
    render(view)
  end

  test "with no monitor running it says so, and claims nothing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/activity")

    assert has_element?(view, "#sidebar-status[data-state=unknown]", "Status monitor not running")
    refute has_element?(view, "#sidebar-status", "System ready")
  end

  test "shows the monitor's result", %{conn: conn} do
    start_supervised!({SystemStatusMonitor, interval: :manual})
    _ = :sys.get_state(SystemStatusMonitor)

    {:ok, view, _html} = live(conn, ~p"/activity")

    # The test config's Docker client cannot reach a daemon, and tests start no
    # background services.
    assert has_element?(view, "#sidebar-status[data-state=not-ready]", "Docker unreachable")
    assert has_element?(view, "#sidebar-status", "Certificate manager not running")
  end

  test "says the system is ready only when every check passed", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/activity")

    broadcast(view, status([]))

    assert has_element?(view, "#sidebar-status[data-state=ready]", "System ready")
  end

  test "names each failure", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/activity")

    broadcast(view, status(database: :unavailable))
    assert has_element?(view, "#sidebar-status[data-state=not-ready]", "Database unavailable")
    refute has_element?(view, "#sidebar-status", "System ready")

    broadcast(view, status(docker: :unreachable))
    assert has_element?(view, "#sidebar-status[data-state=not-ready]", "Docker unreachable")
    refute has_element?(view, "#sidebar-status", "Database unavailable")

    for {module, label} <- @services do
      services =
        for {m, l} <- @services, do: {m, l, if(m == module, do: :not_running, else: :running)}

      broadcast(view, status(services: services))

      assert has_element?(view, "#sidebar-status[data-state=not-ready]", "#{label} not running")
    end
  end

  # The factory's user is an administrator, so this reaches the :admin live_session.
  test "follows the broadcasts on an admin page too", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spaces")

    broadcast(view, status(docker: :unreachable))
    assert has_element?(view, "#sidebar-status", "Docker unreachable")

    broadcast(view, status([]))
    assert has_element?(view, "#sidebar-status[data-state=ready]", "System ready")
  end
end
