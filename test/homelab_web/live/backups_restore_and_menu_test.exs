defmodule HomelabWeb.BackupsRestoreAndMenuTest do
  @moduledoc """
  Restore on the Backups page asks first and says what it overwrites; the Back up now
  menu closes on Escape and on a click outside it.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.BackupTarget

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    BackupTarget.configure_local()

    template = insert(:app_template, name: "Nextcloud", slug: "nextcloud")

    deployment =
      insert(:deployment,
        tenant: insert(:tenant, name: "Home"),
        app_template: template,
        status: :running,
        external_id: "restore_container"
      )

    backup =
      insert(:backup_job,
        deployment: deployment,
        status: :completed,
        snapshot_id: "restore_snap_1",
        manifest: %{"mounts" => [%{"path" => "/config"}, %{"path" => "/var/www/html"}]},
        scheduled_at: ~U[2026-12-01 04:15:00Z],
        completed_at: ~U[2026-12-01 04:16:00Z]
      )

    {:ok, deployment: deployment, backup: backup}
  end

  describe "Restore" do
    test "asks before restoring, naming the app and what is overwritten", %{
      conn: conn,
      backup: backup
    } do
      {:ok, view, _html} = live(conn, ~p"/backups")

      view |> element("#restore-#{backup.id}") |> render_click()

      assert has_element?(view, "#restore-dialog")
      assert has_element?(view, "#restore-dialog-title", "Nextcloud")

      assert has_element?(view, "#restore-dialog-paths li", "/config")
      assert has_element?(view, "#restore-dialog-paths li", "/var/www/html")
      assert has_element?(view, "#restore-dialog", "The app stops")
      assert has_element?(view, "#restore-dialog", "Dec 01, 2026 04:15")

      assert Homelab.Backups.list_pending_restores() == []
    end

    test "Keep it closes the dialog without restoring", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      view |> element("#restore-#{backup.id}") |> render_click()
      view |> element("#restore-cancel") |> render_click()

      refute has_element?(view, "#restore-dialog")
      assert Homelab.Backups.list_pending_restores() == []
    end

    test "Escape closes the dialog without restoring", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      view |> element("#restore-#{backup.id}") |> render_click()
      view |> element("#restore-dialog") |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, "#restore-dialog")
      assert Homelab.Backups.list_pending_restores() == []
    end

    test "confirming queues one restore, and a second is refused while it waits", %{
      conn: conn,
      backup: %{id: backup_id}
    } do
      {:ok, view, _html} = live(conn, ~p"/backups")

      view |> element("#restore-#{backup_id}") |> render_click()
      view |> element("#restore-confirm") |> render_click()

      refute has_element?(view, "#restore-dialog")
      assert has_element?(view, "#flash-info", "Restore started.")
      assert has_element?(view, "#backup-restore-#{backup_id}", "Restore queued")
      assert [%{backup_job_id: ^backup_id}] = Homelab.Backups.list_pending_restores()

      view |> element("#restore-#{backup_id}") |> render_click()

      refute has_element?(view, "#restore-dialog")
      assert has_element?(view, "#flash-error", "already being restored")
      assert [_only] = Homelab.Backups.list_pending_restores()
    end
  end

  describe "the Back up now menu" do
    test "closes on Escape", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      view |> element("#backup-now-button") |> render_click()
      assert has_element?(view, "#backup-dropdown")

      view |> element("#backup-now") |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, "#backup-dropdown")
      assert has_element?(view, "#backup-now-button[aria-expanded=false]")
    end

    test "closes on a click outside it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      view |> element("#backup-now-button") |> render_click()

      # A click outside fires the wrapper's phx-click-away, which the browser sends.
      assert has_element?(view, "#backup-now[phx-click-away=close_backup_dropdown]")
      render_click(view, "close_backup_dropdown", %{})

      refute has_element?(view, "#backup-dropdown")
    end

    test "binds no window keys while closed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      refute has_element?(view, "#backup-now[phx-window-keydown]")
      refute has_element?(view, "#backup-now[phx-click-away]")
    end
  end
end
