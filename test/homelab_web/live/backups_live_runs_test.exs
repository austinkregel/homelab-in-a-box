defmodule HomelabWeb.BackupsLiveRunsTest do
  @moduledoc """
  The Backups page follows runs it did not start, and Back up now hands its run to the
  scheduler and shows it queued, then running, the way the deployment page does.

  The page read its jobs once at mount and again only after its own button, so a
  scheduled run, a run from the deployment page or the API, or a run finishing later
  never showed until a reload.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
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
    BackupTarget.confirm_recovery_key()
    template = insert(:app_template, slug: "followed")
    deployment = insert(:deployment, app_template: template)

    %{deployment: deployment}
  end

  defp sync(view), do: _ = :sys.get_state(view.pid)

  defp open_menu(view), do: render_click(view, "toggle_backup_dropdown", %{})

  test "a run started elsewhere appears without a reload", %{conn: conn, deployment: dep} do
    {:ok, view, _html} = live(conn, ~p"/backups")

    {:ok, job} =
      Backups.create_backup_job(%{deployment_id: dep.id, scheduled_at: DateTime.utc_now()})

    sync(view)
    assert has_element?(view, "#backup-#{job.id}")
  end

  test "a run finishing elsewhere updates its row and the coverage", %{
    conn: conn,
    deployment: dep
  } do
    job =
      insert(:backup_job, deployment: dep, status: :running, manifest: backup_manifest(dep))

    {:ok, view, _html} = live(conn, ~p"/backups")
    refute view |> element("#coverage-#{dep.id}") |> render() =~ "Protected"

    {:ok, _job} = Backups.complete_backup(job, "snap-1", 10)
    sync(view)

    assert view |> element("#backup-#{job.id}") |> render() =~ "Completed"
    assert view |> element("#coverage-#{dep.id}") |> render() =~ "Protected"
  end

  test "an app with a due run shows it queued and can't be queued again", %{
    conn: conn,
    deployment: dep
  } do
    insert(:backup_job,
      deployment: dep,
      status: :pending,
      scheduled_at: DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    )

    {:ok, view, _html} = live(conn, ~p"/backups")
    open_menu(view)

    assert has_element?(view, "#backup-now-#{dep.id}[disabled]")
    assert view |> element("#backup-now-#{dep.id}-state") |> render() =~ "Backup queued"
  end

  test "an app with a running backup says so", %{conn: conn, deployment: dep} do
    insert(:backup_job, deployment: dep, status: :running)

    {:ok, view, _html} = live(conn, ~p"/backups")
    open_menu(view)

    assert has_element?(view, "#backup-now-#{dep.id}[disabled]")
    assert view |> element("#backup-now-#{dep.id}-state") |> render() =~ "Backing up"
  end

  test "an app with nothing under way can be backed up", %{conn: conn, deployment: dep} do
    {:ok, view, _html} = live(conn, ~p"/backups")
    open_menu(view)

    assert has_element?(view, "#backup-now-#{dep.id}")
    refute has_element?(view, "#backup-now-#{dep.id}[disabled]")
    refute has_element?(view, "#backup-now-#{dep.id}-state")
  end

  test "Back up now queues a run for the scheduler and the page follows it to the end", %{
    conn: conn,
    deployment: dep
  } do
    BackupTarget.seed_service!("followed", %{"a.txt" => "data"})

    start_supervised!(
      {Homelab.Services.BackupSupervisor, enabled: false, interval: :timer.hours(1)}
    )

    Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic(dep.id))
    {:ok, view, _html} = live(conn, ~p"/backups")
    open_menu(view)

    html = render_click(view, "trigger_backup", %{"deployment_id" => to_string(dep.id)})
    assert html =~ "Backup triggered."

    job = await_completed(dep.id)
    sync(view)

    assert view |> element("#backup-#{job.id}") |> render() =~ "Completed"
    open_menu(view)
    refute has_element?(view, "#backup-now-#{dep.id}-state")
  end

  defp await_completed(deployment_id) do
    case Homelab.Repo.get_by(BackupJob, deployment_id: deployment_id) do
      %BackupJob{status: :completed} = job ->
        job

      _ ->
        assert_receive {:backup_job_changed, ^deployment_id}, 5_000
        await_completed(deployment_id)
    end
  end
end
