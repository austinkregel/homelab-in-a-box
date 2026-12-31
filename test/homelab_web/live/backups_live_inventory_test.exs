defmodule HomelabWeb.BackupsLiveInventoryTest do
  @moduledoc """
  The Backups page, and an app's Backups tab, after the destination was looked at: backups
  HIAB had no record of are there to restore from, and those that are gone are not.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Keys, StoredManifest}
  alias Homelab.BackupTarget
  alias Homelab.Repo

  setup :set_mox_global

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    target = BackupTarget.configure_local()
    BackupTarget.confirm_recovery_key()
    template = insert(:app_template, name: "Notes", slug: "notes")
    space = insert(:tenant, name: "Orchard")
    app = insert(:deployment, tenant: space, app_template: template, external_id: nil)
    BackupTarget.seed_service!("notes", %{"a.txt" => "data"})
    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: app))
    %{root: target.backup_root, app: app, job: job}
  end

  defp open(conn, path \\ ~p"/backups") do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "an archive with no record is under its app, with Restore", ctx do
    Repo.delete!(ctx.job)
    view = open(ctx.conn)

    [found] = Repo.all(BackupJob)
    assert has_element?(view, "#backup-#{found.id}", "Notes")
    assert has_element?(view, "#backup-#{found.id}", "Orchard")
    assert has_element?(view, "#restore-#{found.id}", "Restore…")
    assert has_element?(view, "#backup-kept-#{found.id}", "no record of having made it")
    assert has_element?(view, "#snapshot-0", "Tracked")

    view |> element("#restore-#{found.id}") |> render_click()
    assert has_element?(view, "#restore-dialog", "Restore Notes")
    view |> element("#restore-confirm") |> render_click()
    assert [%{backup_job_id: id}] = Backups.list_pending_restores()
    assert id == found.id

    tab = open(ctx.conn, ~p"/deployments/#{ctx.app.id}?tab=backups")
    assert has_element?(tab, "time#backup-job-#{found.id}-started")
  end

  test "an archive of an app there is not says which it is of", ctx do
    {:ok, _} = Homelab.Deployments.delete_deployment(ctx.app)
    view = open(ctx.conn)

    assert has_element?(view, "#snapshot-0 .hl-pill.hl-warning", "No deployment")
    assert has_element?(view, "#snapshot-0", "Notes in Orchard")
  end

  test "a damaged one, and one that nothing can open, say so", ctx do
    Repo.delete!(ctx.job)
    manifest = Path.join(ctx.root, StoredManifest.key(ctx.job.archive_key))
    File.write!(Path.join([manifest, "frames", "00000000"]), "{")
    assert ctx.conn |> open() |> has_element?("#snapshot-0 .hl-pill.hl-error", "Damaged")

    File.rm_rf!(manifest)
    assert ctx.conn |> open() |> has_element?("#snapshot-0 .hl-pill.hl-warning", "No record")
  end

  test "a backup that is gone from the destination has no Restore, and says why", ctx do
    File.rm_rf!(Path.join(ctx.root, ctx.job.archive_key))
    view = open(ctx.conn)

    refute has_element?(view, "#restore-#{ctx.job.id}")
    assert has_element?(view, "#backup-archive-#{ctx.job.id}", "Not at the backup destination")
    assert has_element?(view, "#coverage .hl-pill", "Unprotected")
    assert has_element?(view, "#coverage", "None at the destination")

    tab = open(ctx.conn, ~p"/deployments/#{ctx.app.id}?tab=backups")
    assert has_element?(tab, "#backup-job-#{ctx.job.id}-archive", "Not at the backup destination")
  end

  test "a backup from under another recovery key says so, and has no Restore", ctx do
    File.rm!(Keys.key_path())
    Keys.ensure!()
    view = open(ctx.conn)

    refute has_element?(view, "#restore-#{ctx.job.id}")
    assert has_element?(view, "#backup-archive-#{ctx.job.id}", "Needs another key")
    assert has_element?(view, "#coverage .hl-pill.hl-error", "Unprotected")
    assert has_element?(view, "#coverage", "None can be restored")

    tab = open(ctx.conn, ~p"/deployments/#{ctx.app.id}?tab=backups")
    assert has_element?(tab, "#backup-job-#{ctx.job.id}-archive", "Needs another key")
    assert has_element?(tab, "#backups-never-succeeded", "None can be restored")
  end

  test "a backup that was cut says so, and has no Restore", ctx do
    File.write!(Path.join([ctx.root, ctx.job.archive_key, "frames", "00000000"]), "")
    view = open(ctx.conn)

    refute has_element?(view, "#restore-#{ctx.job.id}")
    assert has_element?(view, "#backup-archive-#{ctx.job.id}", "a part of it is gone")
    assert has_element?(view, "#coverage .hl-pill.hl-error", "Unprotected")
  end

  test "a backup that could not be looked for can be restored, and does not say Protected", ctx do
    File.rename!(ctx.root, ctx.root <> ".disk")
    File.mkdir!(ctx.root)
    view = open(ctx.conn)

    assert has_element?(view, "#coverage .hl-pill.hl-warning", "Could not be checked")
    refute has_element?(view, "#coverage .hl-pill", "Protected")
    assert has_element?(view, "#backup-archive-#{ctx.job.id}", "Not checked")
    assert has_element?(view, "#restore-#{ctx.job.id}")

    volumes = open(ctx.conn, ~p"/deployments/#{ctx.app.id}?tab=volumes")
    assert has_element?(volumes, ".hl-state.hl-ink-warning", "Could not be checked")
  end

  test "a backup that was cut still says so when the destination does not answer", ctx do
    File.write!(Path.join([ctx.root, ctx.job.archive_key, "frames", "00000000"]), "")
    open(ctx.conn)
    File.rename!(ctx.root, ctx.root <> ".disk")
    File.mkdir!(ctx.root)
    view = open(ctx.conn)

    assert has_element?(view, "#repository-error")
    refute has_element?(view, "#restore-#{ctx.job.id}")
    assert has_element?(view, "#backup-archive-#{ctx.job.id}", "a part of it is gone")
    assert has_element?(view, "#coverage .hl-pill.hl-error", "Unprotected")
    assert has_element?(view, "#coverage", "None can be restored")
  end
end
