defmodule Homelab.Backups do
  @moduledoc """
  Context for managing backup jobs and orchestrating backups.
  """

  import Ecto.Query
  alias Homelab.Accounts
  alias Homelab.Backups.Archive
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.BackupSchedule
  alias Homelab.Backups.Failure
  alias Homelab.Backups.Retention
  alias Homelab.Backups.TargetConfig
  alias Homelab.Deployments.Deployment
  alias Homelab.Deployments.PermanentHome
  alias Homelab.Notifications
  alias Homelab.Repo
  alias Homelab.Services.ActivityLog

  @doc """
  Every deployment paired with the state of its protection.

  The Backups page listed backup *jobs*, and a job is deleted with its deployment,
  so the page went empty exactly when something had been lost. Coverage asks the
  opposite question — which apps are protected — and so always has rows to show.

  `:unprotected` means no job has ever been created, `:unverified` means jobs exist
  but none has completed, `:protected` means at least one has. `:schedule` is the
  deployment's `BackupSchedule`, or nil when none was ever set.
  """
  def coverage do
    jobs_by_deployment =
      BackupJob
      |> Repo.all()
      |> Enum.group_by(& &1.deployment_id)

    schedules = BackupSchedule |> Repo.all() |> Map.new(&{&1.deployment_id, &1})

    Homelab.Deployments.list_deployments()
    |> Enum.map(fn deployment ->
      jobs = Map.get(jobs_by_deployment, deployment.id, [])
      completed = Enum.filter(jobs, &(&1.status == :completed))

      %{
        deployment: deployment,
        jobs: jobs,
        schedule: Map.get(schedules, deployment.id),
        last_completed_at:
          completed
          |> Enum.map(& &1.completed_at)
          |> Enum.reject(&is_nil/1)
          |> Enum.max(fn -> nil end),
        state:
          cond do
            completed != [] -> :protected
            jobs != [] -> :unverified
            true -> :unprotected
          end
      }
    end)
  end

  @doc """
  What is actually in the backup repository, each snapshot marked with whether a
  deployment it belongs to still exists.

  A snapshot belongs to the deployment of a backup job that recorded it, and to the
  deployments of the service whose directory it archived, which its key names: a
  backup writes its archive to `<template slug>/<timestamp>`. Deleting a job leaves its
  snapshot with that service's deployments.

  A snapshot outlives the deployment that wrote it: `destroy_deployment/1` deletes
  the `backup_jobs` rows by cascade and never touches the repository. `:orphaned`
  snapshots are what that leaves behind — real data, still costing real space, that no
  deployment in the app can restore.
  """
  def repo_snapshots do
    # Reading the destination touches storage that may be absent, unmounted, or
    # unreachable over the network. This is a read for a page that already renders an
    # error state; it must not take the page down with it.
    try do
      with {:ok, target, config} <- TargetConfig.resolve(),
           {:ok, objects} <- target.list(config, "") do
        {:ok, mark_orphans(objects)}
      end
    rescue
      error -> {:error, Exception.message(error)}
    catch
      :exit, reason -> {:error, reason}
    end
  end

  defp mark_orphans(objects) do
    # A job's deployment exists while the job does: jobs are deleted with it by cascade.
    recorded =
      BackupJob
      |> where([b], not is_nil(b.archive_key))
      |> select([b], b.archive_key)
      |> Repo.all()
      |> MapSet.new()

    deployed_services =
      Deployment
      |> join(:inner, [d], t in assoc(d, :app_template))
      |> select([_d, t], t.slug)
      |> distinct(true)
      |> Repo.all()
      |> MapSet.new()

    Enum.map(objects, fn object ->
      key = Map.get(object, :key) || Map.get(object, "key")
      [service | _] = Path.split(key)

      belongs? =
        MapSet.member?(recorded, key) or MapSet.member?(deployed_services, service)

      object
      |> Map.put(:id, key)
      |> Map.put(:state, if(belongs?, do: :tracked, else: :orphaned))
    end)
  end

  def list_backup_jobs do
    BackupJob
    |> preload(deployment: [:tenant, :app_template])
    |> order_by(desc: :scheduled_at)
    |> Repo.all()
  end

  @doc """
  Backup jobs belonging to one tenant, via their deployments.

  `list_backup_jobs/0` is every tenant's jobs; that is right for the operator's own
  views, and wrong for anything addressed by an API caller. There is no `tenant_id` on
  `backup_jobs` — the tenant is reached through the deployment, so the scope has to be a
  join rather than a `where`.
  """
  def list_backup_jobs_for_tenant(tenant_id) do
    BackupJob
    |> join(:inner, [b], d in assoc(b, :deployment))
    |> where([_b, d], d.tenant_id == ^tenant_id)
    |> preload(deployment: [:tenant, :app_template])
    |> order_by([b], desc: b.scheduled_at)
    |> Repo.all()
  end

  @doc """
  One backup job, but only if it belongs to this tenant.

  Returns `{:error, :not_found}` for a job that exists under a different tenant — a
  caller must not be able to tell "not yours" from "does not exist", and every consumer
  of this already turns `:not_found` into a 404.
  """
  def get_backup_job_for_tenant(tenant_id, id) do
    BackupJob
    |> join(:inner, [b], d in assoc(b, :deployment))
    |> where([b, d], b.id == ^id and d.tenant_id == ^tenant_id)
    |> preload(deployment: [:tenant, :app_template])
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      job -> {:ok, job}
    end
  end

  def list_backup_jobs_for_deployment(deployment_id) do
    BackupJob
    |> where(deployment_id: ^deployment_id)
    |> order_by(desc: :scheduled_at)
    |> Repo.all()
  end

  def list_due_backups(now) do
    BackupJob
    |> where(status: :pending)
    |> where([b], b.scheduled_at <= ^now)
    |> preload(deployment: [:tenant, :app_template])
    |> Repo.all()
  end

  def get_backup_job(id) do
    case Repo.get(BackupJob, id) |> Repo.preload(deployment: [:tenant, :app_template]) do
      nil -> {:error, :not_found}
      job -> {:ok, job}
    end
  end

  @doc """
  Per-deployment backups topic. Every write to one of the deployment's jobs is announced
  here as `{:backup_job_changed, deployment_id}`, so a page showing them can re-read.
  """
  def topic(deployment_id), do: "backups:deployment:#{deployment_id}"

  @doc """
  Every deployment's backups topic. Each write announced on a deployment's own topic is
  announced here too, so a page showing every deployment's jobs follows deployments
  created after it subscribed. A deployment created or deleted is announced here as
  `{:deployment_changed, deployment_id}` (see `announce_deployment_change/1`), and a
  change to the backup destination as `:destination_changed` (see
  `announce_destination_change/0`).
  """
  def topic, do: "backups:deployments"

  @doc """
  Announces on `topic/0` that the backup destination's settings were written, so a page
  listing the repository (`repo_snapshots/0`) reads the destination they name now.

  Call it once the settings are written: a subscriber re-reads them.
  """
  def announce_destination_change do
    :ok = Phoenix.PubSub.broadcast(Homelab.PubSub, topic(), :destination_changed)
  end

  @doc """
  Announces on `topic/0` that a deployment was created or deleted. Either one changes
  `coverage/0`, which has a row per deployment, and a deletion also deletes the
  deployment's jobs by cascade, which no job write announces.

  Call it once the change is committed: a subscriber re-reads on its own connection.
  """
  def announce_deployment_change(deployment_id) do
    :ok =
      Phoenix.PubSub.broadcast(Homelab.PubSub, topic(), {:deployment_changed, deployment_id})
  end

  def create_backup_job(attrs) do
    %BackupJob{}
    |> BackupJob.changeset(attrs)
    |> Repo.insert()
    |> announce_change()
  end

  @doc "The deployment's backup schedule, or nil when none was ever set."
  def get_schedule(deployment_id) do
    Repo.get_by(BackupSchedule, deployment_id: deployment_id)
  end

  @doc """
  Turns a deployment's daily backup on or off and sets its UTC time of day. Turning it
  on, or changing the time, places the next slot at the first one after now; a save that
  changes neither keeps the slot the schedule is waiting on.
  """
  def put_schedule(deployment_id, attrs) do
    schedule = get_schedule(deployment_id) || %BackupSchedule{deployment_id: deployment_id}

    schedule
    |> BackupSchedule.changeset(attrs, DateTime.utc_now())
    |> Repo.insert_or_update()
    |> case do
      {:ok, schedule} ->
        :ok = announce_schedule_change(deployment_id)
        {:ok, schedule}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  # A schedule changes what the deployment's Backups tab and the Backups page's coverage
  # show, so both are told, as for a run.
  defp announce_schedule_change(deployment_id) do
    for topic <- [topic(deployment_id), topic()] do
      :ok =
        Phoenix.PubSub.broadcast(
          Homelab.PubSub,
          topic,
          {:backup_schedule_changed, deployment_id}
        )
    end

    :ok
  end

  @doc """
  Takes every enabled schedule whose slot has come, and queues a scheduled run for each.

  Taking a slot moves the schedule's `next_run_at` to the first slot after `now`, as a
  compare-and-set on the slot it read: a slot is taken once, and a schedule whose slots
  passed while HIAB was down is taken once, not once per slot missed.

  A deployment that already has a run queued or running gets no second one: that slot is
  skipped, and the activity feed says so. Returns `{:queued, job}` or `{:skipped,
  schedule}` for each slot taken.
  """
  def take_due_schedules(%DateTime{} = now) do
    BackupSchedule
    |> where([s], s.enabled and s.next_run_at <= ^now)
    |> preload(deployment: [:app_template])
    |> Repo.all()
    |> Enum.flat_map(&take_slot(&1, now))
  end

  defp take_slot(%BackupSchedule{} = schedule, now) do
    slot = schedule.next_run_at
    next = BackupSchedule.next_slot(schedule.time_of_day, now)

    {:ok, taken} =
      Repo.transaction(fn ->
        {count, _} =
          BackupSchedule
          |> where([s], s.id == ^schedule.id and s.next_run_at == ^slot and s.enabled)
          |> Repo.update_all(set: [next_run_at: next, updated_at: naive_now()])

        cond do
          count == 0 ->
            []

          run_in_flight?(schedule.deployment_id) ->
            [{:skipped, schedule}]

          true ->
            job =
              Repo.insert!(%BackupJob{
                deployment_id: schedule.deployment_id,
                scheduled_at: slot,
                trigger: :scheduled
              })

            [{:queued, job}]
        end
      end)

    Enum.each(taken, &announce_taken_slot/1)
    taken
  end

  defp run_in_flight?(deployment_id) do
    BackupJob
    |> where([b], b.deployment_id == ^deployment_id and b.status in [:pending, :running])
    |> Repo.exists?()
  end

  defp announce_taken_slot({:queued, job}), do: announce_change({:ok, job})

  defp announce_taken_slot({:skipped, schedule}) do
    label = deployment_label(schedule.deployment)

    ActivityLog.warn(
      "backups",
      "Scheduled backup of #{label} skipped: a backup of it was already queued or running",
      %{deployment_id: schedule.deployment_id}
    )
  end

  @doc """
  Moves a `:pending` job to `:running`, as a compare-and-set on the row.

  Two starters can hold the same pending job: the scheduler picks up every due job on
  each check, and a check can come before the run it dispatched last time has started.
  Exactly one of them gets `{:ok, job}`; the rest get `{:error, :not_pending}` and must
  not run it.
  """
  def start_backup(%BackupJob{id: id}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    query =
      from(b in BackupJob, where: b.id == ^id and b.status == :pending, select: b)

    case Repo.update_all(query,
           set: [status: :running, started_at: now, updated_at: naive_now()]
         ) do
      {1, [running]} -> announce_change({:ok, running})
      {0, []} -> {:error, :not_pending}
    end
  end

  @doc """
  Fails a run whose process started the job and exited before it recorded an outcome,
  with `reason` as the exit reason. A run that recorded its outcome first is left as it
  is.

  Only the process that started the job (`start_backup/1` returned `{:ok, job}` to it)
  may be passed here: the job is failed by id, so a run that exited without starting it
  would fail whichever run did.
  """
  def fail_abandoned_run(job_id, reason) do
    case fail_running(from(b in BackupJob, where: b.id == ^job_id), {:runner_exited, reason}) do
      [job] -> {:ok, job}
      [] -> {:error, :not_running}
    end
  end

  @doc """
  Fails every run still marked `:running`. Only correct when no run can be in flight:
  `Homelab.Services.BackupScheduler` calls it as it starts, before it dispatches any.
  """
  def fail_interrupted_runs do
    fail_running(BackupJob, :interrupted_by_restart)
  end

  defp fail_running(query, reason) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {_count, failed} =
      query
      |> where([b], b.status == :running)
      |> select([b], b)
      |> Repo.update_all(
        set: [
          status: :failed,
          completed_at: now,
          error_message: Failure.to_message(reason),
          updated_at: naive_now()
        ]
      )

    for job <- failed do
      emit_finished({:ok, job})
      announce_change({:ok, job})
      announce_failure_in_task(job, reason)
    end

    failed
  end

  # `fail_running/2` runs inside `Homelab.Services.BackupScheduler` (its init and its
  # :DOWN handler). An announcement that raised there would take the scheduler down and,
  # through `Homelab.Services.BackupSupervisor`'s one_for_all, every run in flight with
  # it. So it runs as a task of its own, whose crash is reported as a crash and touches
  # nothing else.
  defp announce_failure_in_task(job, reason) do
    {:ok, _pid} =
      Task.Supervisor.start_child(Homelab.Backups.RunSupervisor, fn ->
        job
        |> Repo.preload(deployment: [:app_template])
        |> Map.fetch!(:deployment)
        |> announce_failure(reason)
      end)
  end

  @doc """
  Reports a run that exited abnormally without leaving a job of its own `:running` for
  `fail_abandoned_run/2` to fail. `job` is the job as the scheduler dispatched it, with
  its deployment and template, and `stage` is how far the run got:

    * `:before_start` - it exited before `start_backup/1` gave it the job. The job is
      left as it is: still `:pending`, or another run's.
    * `:started` - it started the job. Either it recorded its outcome, which
      `run_backup/1` does before announcing it, and crashed announcing it (the row is
      right, but the activity entry or the admins' notifications may be missing), or
      the job was deleted before the run ended.

  The job is read again to tell which, and is gone once its deployment is deleted (the
  jobs are deleted with it), so the report names the app from `job` as dispatched.

  Called from `Homelab.Services.BackupScheduler`'s :DOWN handler, so, like
  `announce_failure_in_task/2`, it reports from a task of its own: a crash there is
  reported as a crash and leaves the scheduler and every run in flight alone.
  """
  def report_run_crash(%BackupJob{} = job, stage, reason)
      when stage in [:before_start, :started] do
    {:ok, _pid} =
      Task.Supervisor.start_child(Homelab.Backups.RunSupervisor, fn ->
        label = deployment_label(job.deployment)
        message = run_crash_message(stage, Repo.get(BackupJob, job.id), label)

        ActivityLog.error("backups", "#{message}: #{exit_message(reason)}", %{
          deployment_id: job.deployment_id,
          reason: inspect(reason)
        })
      end)

    :ok
  end

  defp run_crash_message(:started, %BackupJob{status: outcome}, label)
       when outcome in [:completed, :failed],
       do: "Backup of #{label} #{outcome}, but announcing it failed"

  defp run_crash_message(:started, nil, label),
    do: "A run of the backup of #{label} stopped, and its backup job no longer exists"

  defp run_crash_message(:before_start, %BackupJob{}, label),
    do: "A run of the backup of #{label} stopped before it started"

  defp run_crash_message(:before_start, nil, label),
    do:
      "A run of the backup of #{label} stopped before it started, and its backup job no longer exists"

  defp exit_message({exception, stacktrace}) when is_exception(exception) and is_list(stacktrace),
    do: Exception.message(exception)

  defp exit_message(reason), do: inspect(reason)

  defp naive_now, do: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

  def complete_backup(%BackupJob{} = job, snapshot_id, size_bytes) do
    job
    |> BackupJob.complete_changeset(snapshot_id, size_bytes)
    |> Repo.update()
    |> emit_finished()
    |> announce_change()
  end

  def fail_backup(%BackupJob{} = job, error_message) do
    job
    |> BackupJob.fail_changeset(error_message)
    |> Repo.update()
    |> emit_finished()
    |> announce_change()
  end

  # `[:homelab, :backup, :finished]` for a run whose outcome was just written. Called by
  # the writers of an outcome only: other writes announce a job too (creating one,
  # deleting one) and are not a run finishing.
  defp emit_finished({:ok, %BackupJob{status: status} = job} = result)
       when status in [:completed, :failed] do
    :telemetry.execute([:homelab, :backup, :finished], %{count: 1}, %{
      status: status,
      backup_job_id: job.id,
      deployment_id: job.deployment_id
    })

    result
  end

  defp emit_finished(result), do: result

  # A run is written from a scheduler task, not from the page that asked for it, so the
  # page only learns that it started, finished or failed by being told.
  defp announce_change({:ok, %BackupJob{deployment_id: deployment_id}} = result) do
    :ok = announce_job_change(deployment_id)
    result
  end

  defp announce_change({:error, _changeset} = result), do: result

  @doc """
  Announces on the deployment's topic and on `topic/0` that one of its jobs was written.
  Call it once the write is committed.
  """
  def announce_job_change(deployment_id) do
    for topic <- [topic(deployment_id), topic()] do
      :ok =
        Phoenix.PubSub.broadcast(Homelab.PubSub, topic, {:backup_job_changed, deployment_id})
    end

    :ok
  end

  @doc """
  Archives a deployment's managed data to the configured destination.

  The whole volume goes into one encrypted archive (`Homelab.Backups.Archive`), written
  to whichever destination the operator chose (`Homelab.Backups.TargetConfig`). The
  archive's manifest is stored on the row, because a restore needs the plaintext
  digest, the wrapped data key and the frame layout — none of which a snapshot id
  carries.

  `size_bytes` is the volume's real size now that the writer measures it, so the Size
  column distinguishes a small backup from an empty one.

  Returns `{:error, :not_pending}` without running anything when the job is no longer
  `:pending`, because another run already started it (see `start_backup/1`).
  """
  def execute_backup(%BackupJob{} = job) do
    with {:ok, running_job} <- start_backup(job), do: run_backup(running_job)
  end

  @doc """
  The archiving half of `execute_backup/1`, for a job that `start_backup/1` has just
  moved to `:running` for the caller.
  """
  def run_backup(%BackupJob{status: :running} = running_job) do
    deployment = Repo.preload(running_job, deployment: [:tenant, :app_template]).deployment

    case attempt_backup(deployment) do
      # The outcome is recorded before it is announced, so a notification is only
      # ever raised about a row that has already settled — and an announcement that
      # fails cannot cost the result.
      {:ok, manifest, target_kind} ->
        result = record_archive(running_job, manifest, target_kind)
        announce_success(deployment)

        if running_job.trigger == :scheduled and match?({:ok, _}, result),
          do: prune_in_task(deployment.id)

        result

      {:error, reason} ->
        result = fail_backup(running_job, Failure.to_message(reason))
        announce_failure(deployment, reason)
        result
    end
  end

  # A backup that fails on a schedule has nobody watching a flash message, and until
  # now it wrote nothing to the activity log and raised no notification — so the only
  # trace was a row in a table the page never rendered. Protection silently lapsing is
  # the one failure this feature cannot afford to keep quiet about.
  defp announce_failure(deployment, reason) do
    %{summary: summary} = Failure.describe(reason)
    label = deployment_label(deployment)

    ActivityLog.error("backups", "Backup of #{label} failed: #{summary}", %{
      deployment_id: deployment.id,
      reason: inspect(reason)
    })

    # An announcement that can't be stored raises: a lapse nobody hears about is the
    # failure this exists to prevent. The outcome is already recorded either way.
    notify_admins(deployment, "Backup failed: #{label}", summary)
  end

  @doc """
  Raises an error notification for every administrator, linking to the deployment's
  Backups tab. Raises when one can't be stored.
  """
  def notify_admins(%{id: deployment_id}, title, body) do
    for user <- Accounts.list_admins() do
      {:ok, _notification} =
        Notifications.create(%{
          user_id: user.id,
          title: title,
          body: body,
          severity: "error",
          link: "/deployments/#{deployment_id}?tab=backups"
        })
    end

    :ok
  end

  @doc "What to call a deployment in the activity feed and notifications."
  def deployment_label(%{app_template: %{name: name}}) when is_binary(name), do: name
  def deployment_label(%{id: id}), do: "deployment #{id}"

  # A scheduled run that completed makes the deployment's oldest scheduled backups
  # surplus. Pruning them deletes archives at the destination, which can fail or take
  # time, so it runs apart from the run: the run's outcome is already recorded and
  # announced, and `Retention.prune/1` reports each deletion that fails itself.
  defp prune_in_task(deployment_id) do
    {:ok, _pid} =
      Task.Supervisor.start_child(Homelab.Backups.RunSupervisor, fn ->
        Retention.prune(deployment_id)
      end)

    :ok
  end

  defp announce_success(deployment) do
    ActivityLog.info("backups", "Backup of #{deployment_label(deployment)} completed", %{
      deployment_id: deployment.id
    })

    :ok
  end

  # `managed_root/0` and the local target both raise when unconfigured rather than
  # guessing a path, so a raise here is an ordinary outcome and has to become a failed
  # job. A raise that escaped left `status: :running` with a blank error forever.
  #
  # Reasons travel as terms rather than strings so `Failure` can recognise them; an
  # `inspect` at this boundary would leave it matching on prose.
  defp attempt_backup(deployment) do
    with {:ok, target, config} <- TargetConfig.resolve(),
         source_path = backup_source_path(deployment),
         key = archive_key(deployment),
         opts = [compression: TargetConfig.compression()],
         {:ok, manifest} <- Archive.create(source_path, target, config, key, opts) do
      {:ok, manifest, target.kind()}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, {:exited, reason}}
  end

  # One archive per run, under the service it belongs to, named so that listing the
  # destination is chronological without consulting the database.
  defp archive_key(deployment) do
    stamp =
      DateTime.utc_now() |> DateTime.truncate(:second) |> Calendar.strftime("%Y%m%dT%H%M%SZ")

    Path.join(deployment.app_template.slug, stamp)
  end

  defp record_archive(job, manifest, target_kind) do
    job
    |> BackupJob.archive_changeset(manifest, target_kind)
    |> Repo.update()
    |> emit_finished()
    |> announce_change()
  end

  # Where this deployment's managed data actually is.
  #
  # Was `/data/tenants/<tenant>/<app>` — a directory nothing in this codebase creates.
  # `PermanentHome.backing_dir/2` is per-MOUNT, so a whole-deployment backup takes the
  # service directory that contains every mount's backing dir.
  defp backup_source_path(deployment) do
    PermanentHome.service_dir(deployment.app_template.slug)
  end

  def delete_backup_job(%BackupJob{} = job) do
    job
    |> Repo.delete()
    |> announce_change()
  end

  @doc """
  Restores an archive over the deployment's managed data.

  `Archive.extract/5` assembles the tree beside the destination and moves it in only
  once the plaintext digest matches, so a corrupt or tampered archive leaves the live
  directory untouched rather than half-overwritten.
  """
  def restore_backup(backup_id) when is_binary(backup_id) do
    case Integer.parse(backup_id) do
      {id, ""} -> restore_backup(id)
      _ -> {:error, {:invalid_backup_id, backup_id}}
    end
  end

  def restore_backup(backup_id) when is_integer(backup_id) do
    with {:ok, job} <- get_backup_job(backup_id),
         {:ok, manifest} <- archive_manifest(job),
         {:ok, target} <- TargetConfig.module_for(job.target_kind),
         {:ok, ^target, config} <- TargetConfig.resolve() do
      Archive.extract(manifest, target, config, restore_target(job))
    end
  end

  @doc """
  Streams an archive back, checks it, and writes nothing — the deep verification that
  earns the word "verified".

  A `:completed` row only means a write returned; this is the check that the bytes
  still come back as what went in.
  """
  def verify_backup(%BackupJob{} = job) do
    with {:ok, manifest} <- archive_manifest(job),
         {:ok, target} <- TargetConfig.module_for(job.target_kind),
         {:ok, ^target, config} <- TargetConfig.resolve() do
      Archive.extract(manifest, target, config, nil, verify_only: true)
    end
  end

  # Rows written by the restic provider have no manifest, so there is nothing to read
  # them back with. Saying so beats a decode error from deep inside the archive reader.
  defp archive_manifest(%BackupJob{manifest: manifest}) when is_map(manifest) and manifest != %{},
    do: {:ok, manifest}

  defp archive_manifest(%BackupJob{}), do: {:error, :no_archive_manifest}

  @doc """
  The directory `restore_backup/1` replaces with the archive's contents. Whatever is in
  it when the restore runs is deleted once the restored tree is in place. Raises, as
  `PermanentHome.managed_root/0` does, when no managed root is configured.

  The deployment's own managed directory, not a hardcoded `/data/restore` scratch path
  that no container ever mounts — restoring there succeeded and put the data nowhere
  useful, while the UI flashed "restore completed successfully".
  """
  def restore_target(%BackupJob{deployment: %{app_template: %{slug: slug}}}),
    do: PermanentHome.service_dir(slug)

  def restore_target(%BackupJob{}), do: PermanentHome.managed_root()
end
