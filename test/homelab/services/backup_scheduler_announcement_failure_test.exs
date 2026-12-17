defmodule Homelab.Services.BackupSchedulerAnnouncementFailureTest do
  @moduledoc """
  A run records its outcome before it announces it. When the announcement then crashes,
  the job's row is right, but the admins were never told. The scheduler sees that run
  exit abnormally with nothing left to fail, and says so on the activity feed; it used to
  do nothing, so the only trace was the task's crash report.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups.BackupJob
  alias Homelab.BackupTarget
  alias Homelab.Services.ActivityLog
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor

  @moduletag :capture_log

  test "a failed run whose announcement crashes is reported on the feed, and the scheduler stays up" do
    insert(:user, role: :admin)
    deployment = insert(:deployment, app_template: insert(:app_template, name: "Sonarr"))
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    job = insert(:backup_job, deployment: deployment, scheduled_at: past, status: :pending)

    BackupTarget.unconfigure()
    refuse_notifications()
    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

    start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
    scheduler = Process.whereis(BackupScheduler)
    scheduler_ref = Process.monitor(scheduler)

    BackupScheduler.check_now()

    assert_receive {:activity_event,
                    %{
                      level: :error,
                      message: "Backup of Sonarr failed, but announcing it failed: " <> reason,
                      metadata: %{deployment_id: deployment_id}
                    }},
                   5_000

    assert reason == "ERROR P0001 (raise_exception) notifications refused"
    assert deployment_id == deployment.id

    assert Repo.get!(BackupJob, job.id).status == :failed
    _ = :sys.get_state(BackupScheduler)
    refute_received {:DOWN, ^scheduler_ref, :process, ^scheduler, _reason}
    assert Process.whereis(BackupScheduler) == scheduler
  end

  # Changed inside the test's sandbox transaction, so the trigger is rolled back with it.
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
