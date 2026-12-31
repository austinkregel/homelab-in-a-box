defmodule HomelabWeb.BackupsLiveInstanceTest do
  @moduledoc """
  A backup of HIAB itself is in the Repository list of the Backups page as HIAB's, and
  appears there when it completes.
  """
  use HomelabWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Backups.{Instance, Keys}
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.Settings

  setup :set_mox_global

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    BackupTarget.configure_local(daemon: false)
    DumpDaemon.use!("a dump")
    :ok = Keys.mark_escrowed()
    on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
    :ok
  end

  test "shows up on the open page, once, as HIAB's own", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/backups")
    render_async(view)
    refute has_element?(view, "#snapshot-0")

    {:ok, backup} = Instance.request_backup()
    {:ok, running} = Instance.start_run(backup)
    {:ok, backup} = Instance.run(running)
    render_async(view)

    assert has_element?(view, "#repository-count", "1 snapshot")
    assert has_element?(view, "#snapshot-0", backup.archive_key)
    assert has_element?(view, "#snapshot-0 .hl-pill", "HIAB")
    refute has_element?(view, "#snapshot-0", "No deployment")
    refute has_element?(view, "#snapshot-0", "Tracked")
  end
end
