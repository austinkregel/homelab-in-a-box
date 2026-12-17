defmodule Homelab.BackupsAnnounceTest do
  @moduledoc """
  A failed backup is announced to every admin, and an announcement that can't be stored
  fails loudly instead of vanishing.

  The announcement used to run under `rescue _ -> :ok`. An app whose name filled most of
  its 255 characters made "Backup failed: <name>" too long for the notification's
  varchar(255) title, the insert raised, and the rescue dropped it: protection lapsed and
  nobody was told.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
  alias Homelab.BackupTarget
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor

  @moduletag :capture_log

  defp start_backups do
    start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
  end

  test "a scheduled backup that fails notifies admins about an app with a 250-character name" do
    name = String.duplicate("n", 250)
    admin = insert(:user, role: :admin)
    deployment = insert(:deployment, app_template: insert(:app_template, name: name))
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    job = insert(:backup_job, deployment: deployment, scheduled_at: past, status: :pending)

    BackupTarget.unconfigure()
    Phoenix.PubSub.subscribe(Homelab.PubSub, "notifications:#{admin.id}")

    start_backups()
    BackupScheduler.check_now()

    assert_receive {:notification, notification}, 5_000
    assert notification.title == "Backup failed: #{name}"
    assert notification.severity == "error"
    assert Repo.get!(BackupJob, job.id).status == :failed
  end

  # The scheduler fails a run it finds still running when it starts, and announces that.
  # A notification that can't be stored crashes the task announcing it; the scheduler, and
  # with it every other run, carries on.
  test "an announcement that can't be stored crashes its own task, not the scheduler" do
    insert(:user, role: :admin)
    job = insert(:backup_job, deployment: insert(:deployment), status: :running)
    refuse_notifications()
    test = self()

    # Runs in whichever process inserts the notification, between the failed insert and
    # the raise that follows, and has a watcher monitor that process before it goes on.
    :telemetry.attach(
      "watch-notification-insert",
      [:homelab, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if metadata.source == "notifications", do: watch_announcer(test)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("watch-notification-insert") end)

    start_backups()
    scheduler = Process.whereis(BackupScheduler)
    scheduler_ref = Process.monitor(scheduler)

    assert_receive {:announcer_down, announcer, reason}, 5_000
    assert announcer != scheduler
    assert {%Postgrex.Error{postgres: %{message: "notifications refused"}}, _stack} = reason

    _ = :sys.get_state(BackupScheduler)
    refute_received {:DOWN, ^scheduler_ref, :process, ^scheduler, _reason}
    assert Process.whereis(BackupScheduler) == scheduler
    assert Repo.get!(BackupJob, job.id).status == :failed
  end

  defp watch_announcer(test) do
    announcer = self()

    spawn(fn ->
      ref = Process.monitor(announcer)
      send(announcer, :watching)

      receive do
        {:DOWN, ^ref, :process, ^announcer, reason} ->
          send(test, {:announcer_down, announcer, reason})
      end
    end)

    receive do
      :watching -> :ok
    end
  end

  test "a manual backup that fails notifies admins about an app with a 250-character name" do
    name = String.duplicate("m", 250)
    admin = insert(:user, role: :admin)
    deployment = insert(:deployment, app_template: insert(:app_template, name: name))
    job = insert(:backup_job, deployment: deployment)
    BackupTarget.unconfigure()

    assert {:ok, %BackupJob{status: :failed}} = Backups.execute_backup(job)

    assert [notification] = Homelab.Notifications.list_unread(admin.id)
    assert notification.title == "Backup failed: #{name}"
  end

  # The table is changed inside the test's sandbox transaction, so the trigger is rolled
  # back with it.
  defp refuse_notifications do
    Repo.query!("""
    CREATE FUNCTION refuse_notification() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'notifications refused';
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_notification BEFORE INSERT ON notifications
    FOR EACH ROW EXECUTE FUNCTION refuse_notification()
    """)
  end
end
