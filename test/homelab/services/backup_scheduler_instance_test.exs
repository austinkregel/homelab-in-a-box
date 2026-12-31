defmodule Homelab.Services.BackupSchedulerInstanceTest do
  @moduledoc """
  The scheduler runs a backup of HIAB itself as it runs an app's: one of the two runs it has
  at once, watched until it ends, and failed when it ends without saying how.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{Instance, Keys}
  alias Homelab.Backups.Instance.{Backup, Schedule}
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.Notifications.Notification
  alias Homelab.Services.{ActivityLog, BackupScheduler, BackupSupervisor}
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    BackupTarget.configure_local(daemon: false)
    DumpDaemon.use!("a dump")
    :ok = Keys.mark_escrowed()
    on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())
    :ok
  end

  defp start_scheduler,
    do: start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})

  # `check_now/0` is a cast whose handler sends `:check_schedules` to the scheduler itself,
  # so the second of these returns once the check is done.
  defp check_and_wait do
    BackupScheduler.check_now()
    _ = :sys.get_state(BackupScheduler)
    :sys.get_state(BackupScheduler)
  end

  # Holds each dump until the test releases it.
  defp hold_dumps do
    test = self()

    DumpDaemon.put(
      during: fn ->
        send(test, {:dumping, self()})

        receive do
          :go -> :ok
        end
      end
    )
  end

  defp ended(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    _ = :sys.get_state(BackupScheduler)
    :ok
  end

  test "takes the schedule's slot and runs it in the same check" do
    Repo.update_all(Schedule, set: [next_run_at: ~U[2026-12-01 04:00:00Z]])
    hold_dumps()
    start_scheduler()
    BackupScheduler.check_now()

    assert_receive {:dumping, run}, 5_000
    assert %Backup{status: :running, trigger: :scheduled} = Repo.one(Backup)
    send(run, :go)
    ended(run)

    assert %Backup{status: :completed} = Repo.one(Backup)
  end

  test "is one of the two runs there are at once, ahead of the apps' backups" do
    hold_dumps()
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    for _ <- 1..3, do: insert(:backup_job, scheduled_at: past, status: :pending)
    {:ok, _} = Instance.request_backup()

    start_scheduler()
    BackupScheduler.check_now()
    assert_receive {:dumping, run}, 5_000
    assert BackupScheduler.status().jobs_dispatched >= 2
    assert map_size(:sys.get_state(BackupScheduler).runs) <= 2

    send(run, :go)
    ended(run)
    assert Repo.one(Backup).status == :completed
  end

  test "is failed, and said so, when its run is killed" do
    insert(:user, role: :admin)
    hold_dumps()
    {:ok, backup} = Instance.request_backup()
    start_scheduler()
    BackupScheduler.check_now()

    assert_receive {:dumping, run}, 5_000
    Process.exit(run, :kill)

    assert_receive {:activity_event, %{level: :error, message: "Backup of HIAB failed: " <> why}},
                   5_000

    assert why =~ "stopped before it finished"

    assert %{status: :failed, error_message: "The process running" <> _} =
             Repo.get(Backup, backup.id)

    for pid <- Task.Supervisor.children(Homelab.Backups.RunSupervisor), do: ended(pid)
    assert [%{title: "Backup failed: HIAB"}] = Repo.all(Notification)

    # The container the killed run left holds a copy of the database.
    assert DumpDaemon.removed() == 1
    assert Repo.get(Backup, backup.id).helper_id == nil
  end

  test "is failed when HIAB starts again after going down during it" do
    {:ok, backup} = Instance.request_backup()
    {:ok, _} = Instance.start_run(backup)

    start_scheduler()

    assert_receive {:activity_event,
                    %{level: :error, message: "Backup of HIAB failed: HIAB" <> _}},
                   5_000

    assert Repo.get(Backup, backup.id).status == :failed
    assert {:ok, _} = Instance.request_backup()
  end

  test "stays waiting, and says so, when its run stops before starting it" do
    # Made inside the test's sandbox transaction, so rolled back with it.
    Repo.query!("""
    CREATE FUNCTION refuse_instance_backup() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'start refused';
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_instance_backup BEFORE UPDATE ON instance_backups
    FOR EACH ROW EXECUTE FUNCTION refuse_instance_backup()
    """)

    {:ok, backup} = Instance.request_backup()
    start_scheduler()
    BackupScheduler.check_now()

    assert_receive {:activity_event,
                    %{message: "A run of the backup of HIAB stopped before it started: " <> why}},
                   5_000

    assert why =~ "start refused"
    assert Repo.get(Backup, backup.id).status == :pending
    assert check_and_wait().runs |> map_size() <= 1
  end

  test "keeps its outcome when deleting surplus backups after it crashes" do
    Repo.update_all(Schedule, set: [next_run_at: ~U[2026-12-01 04:00:00Z]])
    Settings.set(Backups.Retention.settings_keys().daily, "not a number")
    on_exit(fn -> Settings.evict(Backups.Retention.settings_keys().daily) end)

    start_scheduler()
    BackupScheduler.check_now()

    assert_receive {:activity_event,
                    %{message: "The backup of HIAB ended, but what follows it failed: " <> why}},
                   5_000

    assert why =~ "not a whole number"
    assert %{status: :completed} = Repo.one(Backup)
  end
end
