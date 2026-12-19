defmodule HomelabWeb.BackupsMemberAccessTest do
  @moduledoc """
  The Backups page is open to members, to read coverage, the repository and the history.
  Backing up, restoring and deleting a run are an administrator's, as they are on the API:
  a member is not offered Back up now, Restore… or Delete, and the server refuses those
  events from a member with an error flash and runs nothing.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Backups
  alias Homelab.BackupTarget

  setup :set_mox_global
  setup :verify_on_exit!

  @refused "Only an administrator can back up, restore or delete backups."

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
        external_id: "member_backup_container"
      )

    backup =
      insert(:backup_job,
        deployment: deployment,
        status: :completed,
        snapshot_id: "member_snap_1",
        scheduled_at: ~U[2026-12-01 04:15:00Z],
        completed_at: ~U[2026-12-01 04:16:00Z]
      )

    {:ok, deployment: deployment, backup: backup}
  end

  describe "a member" do
    setup %{conn: conn} do
      {:ok, conn: log_in_user(conn, insert(:user, role: :member))}
    end

    test "can open the page and read the history", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      assert has_element?(view, "#coverage-table")
      assert has_element?(view, "#backup-#{backup.id}")
    end

    test "is not offered Back up now, Restore… or Delete", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      refute has_element?(view, "#backup-now")
      refute has_element?(view, "#restore-#{backup.id}")
      refute has_element?(view, "#delete-backup-#{backup.id}")
    end

    test "is refused a backup sent to the server, and none is created", %{
      conn: conn,
      deployment: deployment
    } do
      {:ok, view, _html} = live(conn, ~p"/backups")
      before = length(Backups.list_backup_jobs_for_deployment(deployment.id))

      render_hook(view, "trigger_backup", %{"deployment_id" => to_string(deployment.id)})

      assert length(Backups.list_backup_jobs_for_deployment(deployment.id)) == before
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused a restore sent to the server, and none is queued", %{
      conn: conn,
      deployment: deployment
    } do
      BackupTarget.seed_service!("nextcloud", %{"a" => "b"})
      {:ok, backup} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
      assert Backups.check_restorable(backup) == :ok

      {:ok, view, _html} = live(conn, ~p"/backups")
      render_hook(view, "restore", %{"backup_id" => to_string(backup.id)})

      assert has_element?(view, "#flash-error", @refused)
      assert Backups.list_pending_restores() == []
    end

    test "is refused the restore dialog", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      render_hook(view, "confirm_restore", %{"backup_id" => to_string(backup.id)})

      assert has_element?(view, "#flash-error", @refused)
      refute has_element?(view, "#restore-dialog")
    end

    test "is refused deleting a run, and it stays", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      render_hook(view, "delete_backup", %{"backup_id" => to_string(backup.id)})

      assert {:ok, _} = Backups.get_backup_job(backup.id)
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused the Back up now menu", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      render_hook(view, "toggle_backup_dropdown", %{})

      assert has_element?(view, "#flash-error", @refused)
      refute has_element?(view, "#backup-dropdown")
    end
  end

  describe "an administrator" do
    test "is offered Back up now, Restore… and Delete", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      assert has_element?(view, "#backup-now-button")
      assert has_element?(view, "#restore-#{backup.id}")
      assert has_element?(view, "#delete-backup-#{backup.id}")
    end

    test "deletes a run", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      view |> element("#delete-backup-#{backup.id}") |> render_click()

      assert has_element?(view, "#flash-info", "Backup job deleted")
      assert {:error, :not_found} = Backups.get_backup_job(backup.id)
    end
  end
end
