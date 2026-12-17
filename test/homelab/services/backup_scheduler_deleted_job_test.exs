defmodule Homelab.Services.BackupSchedulerDeletedJobTest do
  @moduledoc """
  A run that exits abnormally is reported on the activity feed even when its backup job
  no longer exists, as it doesn't once its deployment is deleted (the jobs go with it).

  The report read the job back to describe it and matched on finding it, so a deleted
  job crashed the report and nothing was said about the run at all.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.TargetConfig
  alias Homelab.BackupTarget
  alias Homelab.Deployments
  alias Homelab.HeldRequests
  alias Homelab.Services.ActivityLog
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    BackupTarget.configure_local()
    template = insert(:app_template, slug: "deleted-job", name: "Paperless")
    deployment = insert(:deployment, app_template: template)
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    job = insert(:backup_job, deployment: deployment, scheduled_at: past, status: :pending)

    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

    %{deployment: deployment, job: job}
  end

  # An S3 destination whose upload is held open, so a run can be caught writing.
  defp hold_uploads(slug) do
    held = HeldRequests.open()
    keys = TargetConfig.settings_keys()

    settings = [
      {keys.kind, "s3"},
      {keys.s3.endpoint, "http://localhost:#{held.bypass.port}"},
      {keys.s3.bucket, "b"},
      {keys.s3.access_key_id, "key"},
      {keys.s3.secret_access_key, "secret"}
    ]

    for {key, value} <- settings, do: Settings.set(key, value, category: "backups")

    on_exit(fn ->
      for {key, _value} <- settings, do: Settings.evict(key)
    end)

    HeldRequests.hold(held, "POST", "/b/#{slug}/:stamp", &Plug.Conn.resp(&1, 500, "released"))

    # The run holding this request open is killed, which closes its connection, and the
    # server shuts the handler down with it. Bypass reports a handler that exited as a
    # failure of the test; here that exit is the point.
    Bypass.pass(held.bypass)
  end

  defp start_scheduler do
    start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
    Process.whereis(BackupScheduler)
  end

  test "a run killed after its deployment was deleted is reported, and the scheduler stays up",
       %{deployment: deployment, job: job} do
    BackupTarget.seed_service!("deleted-job", %{"a.txt" => "data"})
    hold_uploads("deleted-job")
    scheduler = start_scheduler()
    scheduler_ref = Process.monitor(scheduler)

    BackupScheduler.check_now()
    assert_receive {:request_held, _handler}, 5_000
    [runner] = Task.Supervisor.children(Homelab.Backups.RunSupervisor)

    {:ok, _} = Deployments.delete_deployment(deployment)
    refute Repo.get(BackupJob, job.id)

    runner_ref = Process.monitor(runner)
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^runner_ref, :process, ^runner, :killed}

    assert_receive {:activity_event,
                    %{
                      level: :error,
                      message: message,
                      metadata: %{deployment_id: deployment_id}
                    }},
                   5_000

    assert message ==
             "A run of the backup of Paperless stopped, and its backup job no longer exists: :killed"

    assert deployment_id == deployment.id

    _ = :sys.get_state(scheduler)
    refute_received {:DOWN, ^scheduler_ref, :process, ^scheduler, _reason}
  end

  test "a run that exits before starting a job deleted since is reported", %{
    deployment: deployment,
    job: job
  } do
    refuse_starts()
    scheduler = start_scheduler()

    # Deletes the deployment, and with it the job, before the scheduler handles the
    # run's exit.
    delete_on_exit = fn
      :armed, {:in, {:DOWN, _ref, :process, _pid, _reason}}, _state ->
        {:ok, _} = Deployments.delete_deployment(deployment)
        :done

      :armed, _event, _state ->
        :armed
    end

    :ok = :sys.install(scheduler, {delete_on_exit, :armed})

    BackupScheduler.check_now()

    assert_receive {:activity_event, %{level: :error, message: message}}, 5_000

    assert message =~
             ~r/^A run of the backup of Paperless stopped before it started, and its backup job no longer exists: .*start refused/

    refute Repo.get(BackupJob, job.id)
  end

  # Changed inside the test's sandbox transaction, so the trigger is rolled back with it.
  defp refuse_starts do
    Repo.query!("""
    CREATE FUNCTION refuse_backup_start() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'start refused';
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_backup_start BEFORE UPDATE ON backup_jobs
    FOR EACH ROW WHEN (OLD.status = 'pending' AND NEW.status = 'running')
    EXECUTE FUNCTION refuse_backup_start()
    """)
  end
end
