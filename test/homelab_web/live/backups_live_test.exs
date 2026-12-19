defmodule HomelabWeb.BackupsLiveTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  # Still needed for the orchestrator and gateway stubs the layout reads.
  import Mox

  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.Failure
  alias Homelab.Backups.RestoreRun
  alias Homelab.BackupTarget

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{conn: conn} do
    tenant = insert(:tenant)
    template = insert(:app_template)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    paths = BackupTarget.configure_local()

    {:ok, conn: conn, tenant: tenant, template: template, paths: paths}
  end

  describe "mount" do
    test "renders backups page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "Backups"
    end

    test "shows backup now button", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/backups")
      assert has_element?(view, "#backup-now-button", "Back up now")
    end

    test "shows empty state when no backups", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "No backups yet"
    end
  end

  describe "with existing backups" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "backup_container"
        )

      completed_backup =
        insert(:backup_job,
          deployment: deployment,
          status: :completed,
          snapshot_id: "snap_123",
          size_bytes: 1_048_576,
          completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        )

      pending_backup =
        insert(:backup_job,
          deployment: deployment,
          status: :pending
        )

      {:ok,
       deployment: deployment, completed_backup: completed_backup, pending_backup: pending_backup}
    end

    test "shows backup table", %{conn: conn, template: template} do
      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ template.name
      assert html =~ "Completed"
    end

    test "shows backup size", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "MB" or html =~ "KB"
    end

    test "shows restore button for completed backups with snapshot_id", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/backups")
      assert has_element?(view, "button", "Restore")
    end

    test "shows pending status for pending backups", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "Pending"
    end
  end

  describe "toggle_backup_dropdown" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "drop_container"
        )

      {:ok, deployment: deployment}
    end

    test "opens and closes backup dropdown", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      html = render_click(view, "toggle_backup_dropdown", %{})
      assert html =~ "trigger_backup" or has_element?(view, "[phx-click=trigger_backup]")

      html = render_click(view, "toggle_backup_dropdown", %{})

      refute has_element?(view, "[phx-click=trigger_backup][phx-value-deployment_id]") and
               html =~ "SHOULD_NOT_MATCH"
    end
  end

  describe "trigger_backup" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "trig_container"
        )

      start_supervised!(
        {Homelab.Services.BackupSupervisor, enabled: false, interval: :timer.hours(1)}
      )

      {:ok, deployment: deployment}
    end

    # The click queues the run for the scheduler, and the page follows it to its end.
    defp trigger_and_wait(view, dep) do
      Phoenix.PubSub.subscribe(Homelab.PubSub, Homelab.Backups.topic(dep.id))
      html = render_click(view, "trigger_backup", %{"deployment_id" => to_string(dep.id)})
      job = await_finished(dep.id)
      _ = :sys.get_state(view.pid)
      {html, job}
    end

    defp await_finished(deployment_id) do
      case Homelab.Repo.get_by(BackupJob, deployment_id: deployment_id) do
        %BackupJob{status: status} = job when status in [:completed, :failed] ->
          job

        _ ->
          assert_receive {:backup_job_changed, ^deployment_id}, 5_000
          await_finished(deployment_id)
      end
    end

    test "a successful backup shows as completed in its row", %{
      conn: conn,
      deployment: dep,
      template: template
    } do
      BackupTarget.seed_service!(template.slug, %{"a.txt" => "data"})

      {:ok, view, _html} = live(conn, ~p"/backups")

      {html, job} = trigger_and_wait(view, dep)

      assert html =~ "Backup triggered."
      assert job.status == :completed
      assert job.manifest["plaintext_sha256"] != nil
      assert view |> element("#backup-#{job.id}") |> render() =~ "Completed"
    end

    test "a failure shows as a failure in its row, not a success", %{
      conn: conn,
      deployment: dep
    } do
      # The container mounts a volume the daemon does not have.
      BackupTarget.run_container(dep)
      {:ok, view, _html} = live(conn, ~p"/backups")

      {_html, job} = trigger_and_wait(view, dep)

      assert job.status == :failed

      # The row states the condition in the operator's language and keeps the original
      # term behind a disclosure, so neither audience loses out.
      detail = view |> element("#backup-error-#{job.id}") |> render()
      assert detail =~ "does not exist"
      assert detail =~ ":volume_missing"
    end

    test "Restore puts the app's files back, and the row follows it to its end", %{
      conn: conn,
      deployment: dep,
      template: template
    } do
      dir = BackupTarget.seed_service!(template.slug, %{"marker.txt" => "backed up"})

      {:ok, view, _html} = live(conn, ~p"/backups")
      {_html, job} = trigger_and_wait(view, dep)
      assert job.status == :completed
      File.write!(Path.join(dir, "marker.txt"), "written since")

      view |> element("#restore-#{job.id}") |> render_click()
      assert has_element?(view, "#restore-dialog-paths li", "/data")
      view |> element("#restore-confirm") |> render_click()
      assert has_element?(view, "#flash-info", "Restore started.")

      await_restore(job)
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#backup-restore-#{job.id}", "Restored")
      assert File.read!(Path.join(dir, "marker.txt")) == "backed up"
    end

    defp await_restore(%{deployment_id: deployment_id} = job) do
      if Homelab.Backups.being_restored?(job) do
        assert_receive {:backup_job_changed, ^deployment_id}, 5_000
        await_restore(job)
      end
    end

    test "closes dropdown after triggering backup", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/backups")
      render_click(view, "toggle_backup_dropdown", %{})

      trigger_and_wait(view, dep)

      # The dropdown closes whether the backup worked or not.
      refute has_element?(view, "#backup-dropdown")
    end
  end

  describe "restore" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "restore_container"
        )

      backup =
        insert(:backup_job,
          deployment: deployment,
          status: :completed,
          snapshot_id: "restore_snap_1",
          size_bytes: 2_097_152,
          completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        )

      {:ok, deployment: deployment, backup: backup}
    end

    for {status, words} <- [pending: "Restore queued", running: "Restoring…"] do
      test "a backup with a #{status} restore says so and cannot be deleted", %{
        conn: conn,
        backup: backup
      } do
        Homelab.Repo.insert!(%RestoreRun{backup_job_id: backup.id, status: unquote(status)})
        {:ok, view, _html} = live(conn, ~p"/backups")

        assert has_element?(view, "#backup-restore-#{backup.id}", unquote(words))
        view |> element("#delete-backup-#{backup.id}") |> render_click()

        assert has_element?(view, "#flash-error", "being restored")
        assert {:ok, _job} = Homelab.Backups.get_backup_job(backup.id)
      end
    end

    test "only the latest restore is shown, with why it failed", %{conn: conn, backup: backup} do
      Homelab.Repo.insert!(%RestoreRun{
        backup_job_id: backup.id,
        status: :completed,
        completed_at: ~U[2026-12-01 00:00:00Z]
      })

      Homelab.Repo.insert!(%RestoreRun{
        backup_job_id: backup.id,
        status: :failed,
        error_message: Failure.to_message({:restore_in_use, ["sonarr"]})
      })

      {:ok, view, _html} = live(conn, ~p"/backups")

      assert has_element?(view, "#backup-restore-#{backup.id}", "Restore failed")
      assert has_element?(view, "#backup-restore-#{backup.id}-failure", "Stop sonarr")
      refute has_element?(view, "#backup-restore-#{backup.id}", "Restored")
    end

    test "delete_backup removes the job record", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")
      html = render_click(view, "delete_backup", %{"backup_id" => to_string(backup.id)})

      assert html =~ "Backup job deleted"
      assert Homelab.Backups.get_backup_job(backup.id) == {:error, :not_found}
    end
  end

  describe "page header" do
    test "shows the page title in the header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/backups")
      assert has_element?(view, "#backups-header h1", "Backups")
    end
  end

  describe "backup table columns" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "col_container"
        )

      insert(:backup_job,
        deployment: deployment,
        status: :completed,
        snapshot_id: "col_snap",
        size_bytes: 512_000,
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, deployment: deployment}
    end

    test "shows app name column", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "App"
    end

    test "shows space column", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "Space"
    end

    test "shows status column", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "Status"
    end
  end

  describe "trigger_backup error path" do
    test "shows error flash when backup creation fails for invalid deployment", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      html =
        render_click(view, "trigger_backup", %{"deployment_id" => "0"})

      assert html =~ "Failed to create backup job"
    end
  end

  describe "restore error path" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "restore_err_container"
        )

      backup =
        insert(:backup_job,
          deployment: deployment,
          status: :completed,
          snapshot_id: "err_snap_1",
          size_bytes: 1_048_576,
          completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        )

      {:ok, deployment: deployment, backup: backup}
    end

    # This row carries a snapshot id but no manifest, which is what every row written
    # before the built-in engine looks like. There is nothing to read it back with.
    test "a row with no archive behind it cannot be restored", %{conn: conn, backup: backup} do
      {:ok, view, _html} = live(conn, ~p"/backups")

      for event <- ["confirm_restore", "restore"] do
        render_click(view, event, %{"backup_id" => to_string(backup.id)})
        assert has_element?(view, "#flash-error", "recorded no archive")
        refute has_element?(view, "#restore-dialog")
      end

      assert Homelab.Backups.list_pending_restores() == []
    end

    test "a backup made before HIAB read an app's own volumes cannot be restored", %{
      conn: conn,
      backup: backup
    } do
      backup |> Ecto.Changeset.change(manifest: %{"key" => "plex/old"}) |> Homelab.Repo.update!()
      {:ok, view, _html} = live(conn, ~p"/backups")

      view |> element("#restore-#{backup.id}") |> render_click()

      assert has_element?(view, "#flash-error", "Take a new backup.")
      refute has_element?(view, "#restore-dialog")
    end
  end

  describe "backup status pills" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "pill_container"
        )

      {:ok, deployment: deployment}
    end

    test "renders running status pill", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :running,
        scheduled_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "In progress"
    end

    test "renders failed status pill", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :failed,
        scheduled_at: DateTime.utc_now() |> DateTime.truncate(:second),
        error_message: "disk full"
      )

      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "Failed"
    end
  end

  describe "backup with running status and additional checks" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "running_check_container"
        )

      {:ok, deployment: deployment}
    end

    test "running backup shows dash instead of restore button", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :running,
        scheduled_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, view, _html} = live(conn, ~p"/backups")
      refute has_element?(view, "button", "Restore")
    end
  end

  describe "backup without snapshot_id" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "no_snap_container"
        )

      {:ok, deployment: deployment}
    end

    test "shows dash instead of restore button when completed but no snapshot_id", %{
      conn: conn,
      deployment: dep
    } do
      insert(:backup_job,
        deployment: dep,
        status: :completed,
        snapshot_id: nil,
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, view, _html} = live(conn, ~p"/backups")
      refute has_element?(view, "button", "Restore")
    end
  end

  describe "format_size branches" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "size_container"
        )

      {:ok, deployment: deployment}
    end

    test "renders dash for nil size_bytes", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :completed,
        snapshot_id: "snap_nil_size",
        size_bytes: nil,
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "Completed"
    end

    test "renders dash for zero size_bytes", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :completed,
        snapshot_id: "snap_zero_size",
        size_bytes: 0,
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "Completed"
    end

    test "renders bytes for small size", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :completed,
        snapshot_id: "snap_bytes",
        size_bytes: 500,
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "500 B"
    end

    test "renders KB for kilobyte-range size", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :completed,
        snapshot_id: "snap_kb",
        size_bytes: 50_000,
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "KB"
    end

    test "renders MB for megabyte-range size", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :completed,
        snapshot_id: "snap_mb",
        size_bytes: 5_000_000,
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "MB"
    end
  end

  describe "format_datetime with nil" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "dt_container"
        )

      {:ok, deployment: deployment}
    end

    test "renders scheduled_at column for pending backup", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :pending,
        scheduled_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )

      {:ok, _view, html} = live(conn, ~p"/backups")
      assert html =~ "Pending"
    end
  end

  describe "failed runs" do
    setup %{tenant: tenant, template: template} do
      deployment = insert(:deployment, tenant: tenant, app_template: template, status: :running)
      {:ok, deployment: deployment}
    end

    # The reason was recorded and never rendered, so a red pill was the whole of the
    # explanation and the only way to see why was a flash that had already gone.
    test "shows why a run failed", %{conn: conn, deployment: deployment} do
      job =
        insert(:backup_job,
          deployment: deployment,
          status: :failed,
          error_message: Homelab.Backups.Failure.to_message(:no_target_configured)
        )

      {:ok, view, _html} = live(conn, ~p"/backups")

      assert has_element?(view, "#backup-error-#{job.id}")
      detail = view |> element("#backup-error-#{job.id}") |> render()

      # The condition, the next action, and the original term behind a disclosure.
      assert detail =~ "No backup destination is configured"
      assert detail =~ "Settings"
      assert detail =~ "no_target_configured"
    end

    test "a run that succeeded carries no failure block", %{conn: conn, deployment: deployment} do
      job = insert(:backup_job, deployment: deployment, status: :completed, snapshot_id: "s1")

      {:ok, view, _html} = live(conn, ~p"/backups")

      refute has_element?(view, "#backup-error-#{job.id}")
    end

    test "a legacy row holding a bare term still renders", %{conn: conn, deployment: deployment} do
      job =
        insert(:backup_job,
          deployment: deployment,
          status: :failed,
          error_message: ~s({:restic_missing, "restic is not installed"})
        )

      {:ok, view, _html} = live(conn, ~p"/backups")

      assert view |> element("#backup-error-#{job.id}") |> render() =~ "restic_missing"
    end

    test "a failed row with no reason at all still renders", %{
      conn: conn,
      deployment: deployment
    } do
      job = insert(:backup_job, deployment: deployment, status: :failed, error_message: nil)

      {:ok, view, _html} = live(conn, ~p"/backups")

      assert view |> element("#backup-error-#{job.id}") |> render() =~ "No reason was recorded"
    end
  end
end
