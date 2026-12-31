defmodule Homelab.Services.BackupSchedulerRunOwnershipTest do
  @moduledoc """
  A job has one run, and only the run that started it may fail it.

  A check can read a job as `:pending` whose run was dispatched by the check before and has
  not started it yet. Dispatching it again stopped the app twice over, and a second run that
  exited before starting used to fail the job under the first. So the scheduler leaves a
  job alone while it watches a run of it, whatever the row says.

  A run that exits before it starts its job has changed nothing: the job stays due, and is
  tried again later rather than at once.
  """
  use Homelab.DataCase, async: false

  import Ecto.Query
  import Homelab.Factory

  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.TargetConfig
  alias Homelab.BackupTarget
  alias Homelab.HeldRequests
  alias Homelab.Services.ActivityLog
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    BackupTarget.configure_local()
    template = insert(:app_template, slug: "one-run", name: "Paperless")
    deployment = insert(:deployment, app_template: template)
    BackupTarget.seed_service!("one-run", %{"a.txt" => "data"})

    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    job = insert(:backup_job, deployment: deployment, scheduled_at: past, status: :pending)
    {:ok, job: job}
  end

  # An S3 destination whose first request is held open until the test lets it go, so a
  # run can be caught in the middle of writing.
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

    HeldRequests.hold(held, "POST", "/b/#{slug}/:stamp", &Plug.Conn.resp(&1, 403, "released"))
    Bypass.stub(held.bypass, "GET", "/b", &Plug.Conn.resp(&1, 403, "no uploads to list"))
    Bypass.pass(held.bypass)
  end

  # `check_now/0` is a cast whose handler sends `:check_schedules` to the scheduler itself,
  # so the second of these returns once the check is done.
  defp check_and_wait do
    BackupScheduler.check_now()
    _ = :sys.get_state(BackupScheduler)
    _ = :sys.get_state(BackupScheduler)
    :ok
  end

  defp start_scheduler do
    start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
    Process.whereis(BackupScheduler)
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

  test "a job whose run is going is not run again, though its row reads pending", %{job: job} do
    hold_uploads("one-run")
    start_scheduler()

    BackupScheduler.check_now()
    assert_receive {:request_held, handler}, 5_000
    [writer] = Task.Supervisor.children(Homelab.Backups.RunSupervisor)

    {1, _} = Repo.update_all(where(BackupJob, id: ^job.id), set: [status: :pending])
    check_and_wait()

    assert Task.Supervisor.children(Homelab.Backups.RunSupervisor) == [writer]
    assert BackupScheduler.status().jobs_dispatched == 1
    {1, _} = Repo.update_all(where(BackupJob, id: ^job.id), set: [status: :running])

    # That run goes on to record its own outcome: the destination refuses its upload.
    writer_ref = Process.monitor(writer)
    HeldRequests.release(handler)
    assert_receive {:DOWN, ^writer_ref, :process, ^writer, :normal}, 5_000

    finished = Repo.get!(BackupJob, job.id)
    assert finished.status == :failed
    refute finished.error_message =~ "stopped before it finished"
  end

  test "a run that exits before starting its job leaves it due, says so, and waits", %{job: job} do
    refuse_starts()
    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())
    scheduler = start_scheduler()

    BackupScheduler.check_now()

    assert_receive {:activity_event,
                    %{
                      level: :error,
                      message:
                        "A run of the backup of Paperless stopped before it started: " <> reason
                    }},
                   5_000

    assert reason =~ "start refused"
    assert Repo.get!(BackupJob, job.id).status == :pending

    # Twice over, for a check the scheduler sent itself as it handled the exit.
    _ = :sys.get_state(scheduler)
    _ = :sys.get_state(scheduler)
    assert BackupScheduler.status().jobs_dispatched == 1
    assert :sys.get_state(scheduler).runs == %{}
  end
end
