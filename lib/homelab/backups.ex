defmodule Homelab.Backups do
  @moduledoc """
  Context for managing backup jobs and orchestrating backups.
  """

  import Ecto.Query
  alias Homelab.Accounts
  alias Homelab.Backups.Archive
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.BackupSchedule
  alias Homelab.Backups.Contents
  alias Homelab.Backups.Coverage
  alias Homelab.Backups.Destination
  alias Homelab.Backups.Failure
  alias Homelab.Backups.ForgottenArchive
  alias Homelab.Backups.Hold
  alias Homelab.Backups.Instance
  alias Homelab.Backups.Inventory
  alias Homelab.Backups.Keys
  alias Homelab.Backups.Mount
  alias Homelab.Backups.Origin
  alias Homelab.Backups.Restore
  alias Homelab.Backups.RestoreRun
  alias Homelab.Backups.Retention
  alias Homelab.Backups.StoredManifest
  alias Homelab.Backups.TargetConfig
  alias Homelab.Backups.Unfinished
  alias Homelab.Deployments.Deployment
  alias Homelab.Notifications
  alias Homelab.Repo
  alias Homelab.Services.ActivityLog

  require Logger

  @doc """
  Every deployment paired with the state of its protection.

  The Backups page listed backup *jobs*, and a job is deleted with its deployment,
  so the page went empty exactly when something had been lost. Coverage asks the
  opposite question — which apps are protected — and so always has rows to show.

  `:state` is `Homelab.Backups.Coverage.state/1`, and `:last_completed_at` is when the
  newest backup that can be restored finished. `:schedule` is the deployment's
  `BackupSchedule`, or nil when none was ever set.
  """
  def coverage do
    jobs_by_deployment = BackupJob |> Repo.all() |> Enum.group_by(& &1.deployment_id)
    mounts_by_deployment = Mount |> Repo.all() |> Enum.group_by(& &1.deployment_id)
    schedules = BackupSchedule |> Repo.all() |> Map.new(&{&1.deployment_id, &1})
    key_confirmed? = Keys.escrowed?()

    Homelab.Deployments.list_deployments()
    |> Enum.map(fn deployment ->
      jobs = Map.get(jobs_by_deployment, deployment.id, [])
      known = Map.get(mounts_by_deployment, deployment.id, [])

      %{
        deployment: deployment,
        jobs: jobs,
        schedule: Map.get(schedules, deployment.id),
        last_completed_at: last_restorable_at(jobs),
        state: deployment |> Coverage.mounts(jobs, known, key_confirmed?) |> Coverage.state()
      }
    end)
  end

  @doc "When the newest of `jobs` that can be restored finished, or nil."
  def last_restorable_at(jobs) do
    jobs
    |> Enum.filter(&(Coverage.restorable?(&1) and &1.completed_at))
    |> Enum.map(& &1.completed_at)
    |> Enum.max(DateTime, fn -> nil end)
  end

  @doc "The deployment's mounts and what its backups do with each (`Homelab.Backups.Coverage`)."
  def mount_coverage(%Deployment{id: id} = deployment) do
    deployment
    |> Repo.preload([:tenant, :app_template])
    |> Coverage.mounts(
      Repo.all(where(BackupJob, deployment_id: ^id)),
      Repo.all(where(Mount, deployment_id: ^id)),
      Keys.escrowed?()
    )
  end

  @doc """
  Leaves the mount at `path` out of the deployment's backups, or puts it back in them. The
  app is not touched, and backups already made keep what they hold.

  The choice is about what is mounted there now: pointing the mount at something else
  backs that up.
  """
  def put_left_out(%Deployment{} = deployment, path, left_out?) when is_boolean(left_out?) do
    with {:ok, mount} <- find_mount(deployment, path) do
      %Mount{deployment_id: deployment.id, container_path: path}
      |> Ecto.Changeset.change(source: mount.source, left_out: left_out?)
      |> Repo.insert!(
        on_conflict: on_new_choice(mount.source, left_out?),
        conflict_target: [:deployment_id, :container_path]
      )

      verb = if left_out?, do: "left out of", else: "included in"

      ActivityLog.info(
        "backups",
        "#{path} of #{mount.label} is #{verb} its backups",
        %{deployment_id: deployment.id}
      )

      announce_mount_change(deployment.id)
    end
  end

  @doc """
  Leaves the mounts at `paths` out of the backups of a deployment being created, for an
  app HIAB sets up itself. Nothing is announced: it is part of creating the deployment.
  """
  def leave_out(%Deployment{} = deployment, paths) do
    for path <- paths do
      {:ok, mount} = find_mount(deployment, path)

      Repo.insert!(%Mount{
        deployment_id: deployment.id,
        container_path: path,
        source: mount.source,
        left_out: true
      })
    end

    :ok
  end

  # What HIAB saw behind another source at this path says nothing about this one.
  defp on_new_choice(source, left_out?) do
    from m in Mount,
      update: [
        set: [
          left_out: ^left_out?,
          kind: fragment("CASE WHEN ? = ? THEN ? END", m.source, ^source, m.kind),
          storage: fragment("CASE WHEN ? = ? THEN ? END", m.source, ^source, m.storage),
          filesystem: fragment("CASE WHEN ? = ? THEN ? END", m.source, ^source, m.filesystem),
          question: fragment("CASE WHEN ? = ? THEN ? END", m.source, ^source, m.question),
          found: fragment("CASE WHEN ? = ? THEN ? END", m.source, ^source, m.found),
          source: ^source,
          updated_at: ^naive_now()
        ]
      ]
  end

  @doc """
  Answers the question about the mount at `path` (`Homelab.Backups.Mount`): what is there
  now is this host's own, and is backed up from the next run on.
  """
  def confirm_mount(%Deployment{} = deployment, path) do
    case find_mount(deployment, path) do
      {:ok, %{question: %Mount{} = row}} ->
        accept(row)
        announce_mount_change(deployment.id)

      {:ok, %{question: nil}} ->
        {:error, :no_question}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Nothing is mounted there any more, so the files there are the folder's around it.
  defp accept(%Mount{question: :gone} = row), do: Repo.delete!(row, allow_stale: true)

  defp accept(%Mount{found: found} = row) do
    row
    |> Ecto.Changeset.change(storage: :disk, filesystem: found, question: nil, found: nil)
    |> Repo.update!()
  end

  defp find_mount(deployment, path) do
    deployment = Repo.preload(deployment, [:app_template])

    case deployment |> mount_coverage() |> Enum.find(&(&1.path == path)) do
      nil -> {:error, :not_found}
      mount -> {:ok, Map.put(mount, :label, deployment_label(deployment))}
    end
  end

  # What is left out changes what protects the app, so both topics are told, as for a run.
  defp announce_mount_change(deployment_id) do
    for topic <- [topic(deployment_id), topic()] do
      :ok =
        Phoenix.PubSub.broadcast(Homelab.PubSub, topic, {:backup_mounts_changed, deployment_id})
    end

    :ok
  end

  @doc """
  What is actually in the backup repository, each snapshot marked with whether a
  deployment it belongs to still exists.

  A snapshot belongs to the deployment of a backup job that recorded it, and
  `Homelab.Backups.Inventory`, which this has look, records the ones whose manifest names a
  deployment there is. One that names none is `:orphaned`, and so is one without a manifest
  of a service that nothing deploys, which its key names: `<template slug>/<timestamp>`.

  A snapshot outlives the deployment that wrote it: `destroy_deployment/1` deletes
  the `backup_jobs` rows by cascade and never touches the repository. `:orphaned`
  snapshots are what that leaves behind — real data, still costing real space, that no
  deployment in the app can restore.

  Deleting a job leaves its snapshot, `:tracked` as before while its service is deployed.
  `:unrecorded` is one without a job and without a manifest, which nothing can open,
  `:unreadable` one with a damaged manifest, `:other_key` one from under another recovery key
  and `:not_recorded` one that the database did not take. A backup of HIAB itself
  (`Homelab.Backups.Instance`) is `:instance`.

  `:names` has the app and the space, where only the manifest says them.
  """
  def repo_snapshots do
    with {:ok, archives} <- Inventory.look() do
      deployed = deployed_services()

      {:ok,
       for archive <- archives do
         [service | _] = Path.split(archive.key)

         Map.merge(archive, %{
           id: archive.key,
           state: snapshot_state(archive.state, service in deployed)
         })
       end}
    end
  end

  defp snapshot_state(:recorded, _deployed?), do: :tracked
  defp snapshot_state(:forgotten, true), do: :tracked
  defp snapshot_state(:no_manifest, true), do: :unrecorded

  defp snapshot_state(state, _) when state in [:forgotten, :no_manifest, :unmatched],
    do: :orphaned

  defp snapshot_state(state, _deployed?), do: state

  defp deployed_services do
    Deployment
    |> join(:inner, [d], t in assoc(d, :app_template))
    |> select([_d, t], t.slug)
    |> distinct(true)
    |> Repo.all()
  end

  def list_backup_jobs do
    BackupJob
    |> preload([:restores, deployment: [:tenant, :app_template]])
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
    |> preload([:restores, deployment: [:tenant, :app_template]])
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
    |> preload([:restores, deployment: [:tenant, :app_template]])
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      job -> {:ok, job}
    end
  end

  def list_backup_jobs_for_deployment(deployment_id) do
    BackupJob
    |> where(deployment_id: ^deployment_id)
    |> preload(:restores)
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
    _restores = fail_running_restores(RestoreRun, :interrupted_by_restart)
    fail_running(BackupJob, :interrupted_by_restart)
  end

  @doc "`fail_abandoned_run/2` for a restore."
  def fail_abandoned_restore(restore_id, reason) do
    case fail_running_restores(
           from(r in RestoreRun, where: r.id == ^restore_id),
           {:runner_exited, reason}
         ) do
      [restore] -> {:ok, restore}
      [] -> {:error, :not_running}
    end
  end

  defp fail_running_restores(query, reason) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {_count, failed} =
      query
      |> where([r], r.status == :running)
      |> select([r], r)
      |> Repo.update_all(
        set: [
          status: :failed,
          completed_at: now,
          error_message: Failure.to_message(reason),
          updated_at: naive_now()
        ]
      )

    for restore <- Repo.preload(failed, backup_job: [deployment: [:app_template]]) do
      :ok = announce_job_change(restore.backup_job.deployment_id)
      announce_restore_failure_in_task(restore.backup_job.deployment, reason)
      restore
    end
  end

  defp announce_restore_failure_in_task(deployment, reason) do
    {:ok, _pid} =
      Task.Supervisor.start_child(Homelab.Backups.RunSupervisor, fn ->
        %{summary: summary} = Failure.describe(reason)
        label = deployment_label(deployment)

        ActivityLog.error("backups", "Restoring #{label} failed: #{summary}", %{
          deployment_id: deployment.id,
          reason: inspect(reason)
        })

        notify_admins(deployment, "Restore failed: #{label}", summary)
      end)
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
      settle_failure_in_task(job, reason)
    end

    failed
  end

  # Announces the failure, and removes what the run had written.
  #
  # `fail_running/2` runs inside `Homelab.Services.BackupScheduler` (its init and its
  # :DOWN handler). An announcement that raised there would take the scheduler down and,
  # through `Homelab.Services.BackupSupervisor`'s one_for_all, every run in flight with
  # it. So it runs as a task of its own, whose crash is reported as a crash and touches
  # nothing else.
  defp settle_failure_in_task(job, reason) do
    {:ok, _pid} =
      Task.Supervisor.start_child(Homelab.Backups.RunSupervisor, fn ->
        job
        |> Repo.preload(deployment: [:app_template])
        |> Map.fetch!(:deployment)
        |> announce_failure(reason)

        Unfinished.discard(job)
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
  `settle_failure_in_task/2`, it reports from a task of its own: a crash there is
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

  @doc "How a run exited, in a line."
  def exit_message({exception, stacktrace}) when is_exception(exception) and is_list(stacktrace),
    do: Exception.message(exception)

  def exit_message(reason), do: inspect(reason)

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
  Announces that `Homelab.Backups.Inventory` changed what is recorded about the backups of
  these deployments: to each one's topic as any other change of its jobs, and on `topic/0`
  once, as `:archives_checked`, because the page there is one that has it look.
  """
  def announce_checked([]), do: :ok

  def announce_checked(deployment_ids) do
    for id <- Enum.uniq(deployment_ids),
        do: Phoenix.PubSub.broadcast(Homelab.PubSub, topic(id), {:backup_job_changed, id})

    Phoenix.PubSub.broadcast(Homelab.PubSub, topic(), :archives_checked)
  end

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
  Backs up everything a deployment keeps on this host: the files in its volumes and host
  folders, as `Homelab.Backups.Contents` finds them.

  The app is stopped while it is read, and started again however the run ends
  (`Homelab.Backups.Hold`). Everything goes into one encrypted archive
  (`Homelab.Backups.Archive`), written to whichever destination the operator chose
  (`Homelab.Backups.TargetConfig`). The archive's manifest is stored on the row, because a
  restore needs the plaintext digest, the wrapped data key, the frame layout and the list
  of mounts — none of which a snapshot id carries. It is also stored beside the archive
  (`Homelab.Backups.StoredManifest`), for when the row is lost.

  `size_bytes` is the real size of what was read, so the Size column distinguishes a
  small backup from an empty one.

  Returns `{:error, :not_pending}` without running anything when the job is no longer
  `:pending`, because another run already started it (see `start_backup/1`), and
  `{:waiting, job}` with the job `:pending` again when a deploy or another backup has the
  app.
  """
  def execute_backup(%BackupJob{} = job) do
    with {:ok, running_job} <- start_backup(job), do: run_backup(running_job)
  end

  # How long a run waits for a deploy or another backup of the app to end.
  @wait_seconds 60 * 60

  @doc """
  The archiving half of `execute_backup/1`, for a job that `start_backup/1` has just
  moved to `:running` for the caller.
  """
  def run_backup(%BackupJob{status: :running} = running_job) do
    deployment = Repo.preload(running_job, deployment: [:tenant, :app_template]).deployment
    :ok = Unfinished.discard_left(BackupJob)

    case attempt_backup(running_job, deployment) do
      # The outcome is recorded before it is announced, so a notification is only
      # ever raised about a row that has already settled — and an announcement that
      # fails cannot cost the result.
      {:ok, manifest, target_kind} ->
        result = record_archive(running_job, manifest, target_kind)
        announce_success(deployment)

        if running_job.trigger == :scheduled and match?({:ok, _}, result),
          do: prune_in_task(deployment.id)

        :ok = Instance.queue_for_new_apps()
        result

      {:error, {:busy, _by} = reason} ->
        if waited_out?(running_job.scheduled_at),
          do: record_failure(running_job, deployment, reason),
          else: wait_again(running_job)

      {:error, reason} ->
        record_failure(running_job, deployment, reason)
    end
  end

  defp record_failure(job, deployment, reason) do
    result = fail_backup(job, Failure.to_message(reason))
    announce_failure(deployment, reason)
    :ok = Unfinished.discard(job)
    result
  end

  defp waited_out?(%DateTime{} = since),
    do: DateTime.diff(DateTime.utc_now(), since, :second) >= @wait_seconds

  defp wait_again(job) do
    {:ok, job} =
      job
      |> Ecto.Changeset.change(status: :pending, started_at: nil)
      |> Repo.update()
      |> announce_change()

    {:waiting, job}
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
  def notify_admins(%{id: deployment_id}, title, body),
    do: notify_admins_at("/deployments/#{deployment_id}?tab=backups", title, body)

  @doc "`notify_admins/3` with the path to link to."
  def notify_admins_at("/" <> _ = link, title, body) do
    for user <- Accounts.list_admins() do
      {:ok, _notification} =
        Notifications.create(%{
          user_id: user.id,
          title: title,
          body: body,
          severity: "error",
          link: link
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

  # The local target raises when unconfigured rather than guessing a path, so a raise here
  # is an ordinary outcome and has to become a failed job. A raise that escaped left
  # `status: :running` with a blank error forever.
  #
  # Reasons travel as terms rather than strings so `Failure` can recognise them; an
  # `inspect` at this boundary would leave it matching on prose.
  defp attempt_backup(job, deployment) do
    with {:ok, target, config} <- Destination.claim(),
         {:ok, recovery_key} <- Keys.for_backup(),
         store = &store(&1, job, deployment, target, config, recovery_key),
         {:ok, manifest} <- held(deployment, :backup, &archive(&1, deployment, store)),
         manifest = Map.merge(manifest, Origin.about(job, deployment, DateTime.utc_now())),
         :ok <- StoredManifest.write(target, config, manifest, recovery_key) do
      {:ok, manifest, target.kind()}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, {:exited, reason}}
  end

  # One archive per run, under the service it belongs to.
  defp store(source, job, deployment, target, config, recovery_key) do
    key = Archive.new_key(deployment.app_template.slug, job.id)
    :ok = Unfinished.note(job, target, config, [StoredManifest.key(key), key])

    Archive.create(source, target, config, key,
      master_key: Keys.backup_master_key(recovery_key),
      compression: TargetConfig.compression()
    )
  end

  # What can fail without the app having to be down is done before it is stopped.
  defp archive(hold, deployment, store) do
    track = &Hold.track_helper(hold, &1)

    with :ok <- Hold.check_pausable(hold),
         {:ok, plan} <- Contents.plan(deployment, track),
         {:ok, _hold} <- Hold.pause(hold),
         {:ok, %{source: source, entries: entries}} <- Contents.open(plan, track),
         {:ok, archive} <- store.(source) do
      {:ok, StoredManifest.new(archive, Contents.to_manifest(plan, entries))}
    end
  end

  # Runs `fun` with the app held, and gives the app back whatever `fun` does. When that
  # fails the hold stands and `recover_holds/1` tries again: the run's own outcome is not
  # changed by it, and the operator is told.
  defp held(deployment, kind, fun) do
    with {:ok, hold} <- Hold.acquire(deployment, kind) do
      try do
        fun.(hold)
      after
        give_back(hold, deployment)
      end
    end
  end

  defp give_back(hold, deployment) do
    case recover_hold(hold) do
      {:ok, failed} -> announce_not_started(failed)
      {:error, reason} -> announce_still_held(deployment, reason)
    end
  end

  defp announce_not_started(failed),
    do: Enum.each(failed, fn {app, reason} -> announce_not_started(app, reason) end)

  defp announce_not_started(app, reason) do
    label = deployment_label(app)

    ActivityLog.error("backups", "#{label} did not start again after a backup or restore", %{
      deployment_id: app.id,
      reason: inspect(reason)
    })

    notify_admins(
      app,
      "#{label} did not start again",
      "It was stopped for a backup or restore, and Docker could not start it: #{inspect(reason)}"
    )
  end

  defp announce_still_held(app, reason) do
    label = deployment_label(app)

    ActivityLog.error("backups", "#{label} is still stopped after a backup or restore", %{
      deployment_id: app.id,
      reason: inspect(reason)
    })

    notify_admins(
      app,
      "#{label} is still stopped",
      "It was stopped for a backup or restore and could not be given back yet. " <>
        "HIAB keeps trying. The last attempt failed: #{inspect(reason)}"
    )
  end

  # Ends a hold: what a restore left half done is put back first, so that an app is never
  # started on it.
  defp recover_hold(%Hold{id: id}) do
    hold = Repo.get!(Hold, id)

    with :ok <- undo_restore(hold), do: Hold.release(hold)
  end

  defp undo_restore(%Hold{restore: nil}), do: :ok
  defp undo_restore(%Hold{restore: restore} = hold), do: Restore.undo(hold, restore)

  @doc """
  The active holds whose run is gone: HIAB stopped while the run had the app, or the run
  could not give the app back. `running_deployment_ids` are the apps whose runs are alive,
  which only `Homelab.Services.BackupScheduler` knows.
  """
  def orphaned_holds(running_deployment_ids) do
    Enum.reject(Hold.active(), fn hold ->
      Enum.any?(running_deployment_ids, &(&1 in hold.deployment_ids))
    end)
  end

  @doc "Ends `holds`, giving their apps back. Returns the ones that still stand."
  def recover_holds(holds) do
    Enum.filter(holds, fn hold ->
      case recover_hold(hold) do
        {:ok, failed} ->
          announce_recovered(hold)
          announce_not_started(failed)
          false

        {:error, reason} ->
          Logger.error("[backups] hold #{hold.id} still stands: #{inspect(reason)}")
          true
      end
    end)
  end

  # The apps are gone when they were deleted with their space while the hold stood.
  defp announce_recovered(%Hold{kind: kind, deployment_ids: ids}) do
    for {_id, deployment} <- Homelab.Deployments.by_ids(Enum.take(ids, 1)) do
      ActivityLog.warn(
        "backups",
        "#{deployment_label(deployment)} was still stopped by a #{kind} that did not " <>
          "finish, and has been given back",
        %{deployment_id: deployment.id}
      )
    end
  end

  defp record_archive(job, manifest, target_kind) do
    job
    |> BackupJob.archive_changeset(manifest, target_kind)
    |> Repo.update()
    |> emit_finished()
    |> announce_change()
  end

  @doc """
  Deletes a backup's record for the operator. Its archive stays at the destination, and is
  not recorded again.
  """
  def delete_backup_job(%BackupJob{} = job) do
    if job.archive_key,
      do: Repo.insert!(%ForgottenArchive{archive_key: job.archive_key}, on_conflict: :nothing)

    delete_record(job)
  end

  @doc "Deletes the record of a backup whose archive is deleted."
  def delete_record(%BackupJob{} = job) do
    job
    |> Repo.delete()
    |> announce_change()
  end

  @doc """
  Asks for a backup to be put back. `Homelab.Services.BackupScheduler` runs it.

  Refused without asking for anything when the backup has no archive to restore, or
  lists no mounts because it was made before backups held an app's own volumes and
  folders, and when a restore of the same app is already waiting or running.
  """
  def request_restore(backup_id) do
    with {:ok, job} <- get_backup_job(backup_id),
         :ok <- check_restorable(job) do
      %RestoreRun{backup_job_id: job.id}
      |> Repo.insert()
      |> announce_restore(job.deployment_id)
    end
  end

  @doc "Whether `request_restore/1` would take this backup now."
  def check_restorable(%BackupJob{} = job) do
    with {:ok, manifest} <- archive_manifest(job),
         :ok <- lists_mounts(manifest),
         :ok <- still_there(job),
         do: no_restore_in_flight(job.deployment_id)
  end

  # One that could not be looked for is tried: a restore reads the whole archive before it
  # stops the app.
  defp still_there(%BackupJob{archive_state: :missing}), do: {:error, :archive_missing}
  defp still_there(%BackupJob{archive_state: :damaged}), do: {:error, :archive_damaged}
  defp still_there(%BackupJob{archive_state: :other_key}), do: {:error, :key_mismatch}
  defp still_there(%BackupJob{}), do: :ok

  @doc "Whether a restore of this backup is waiting or running."
  def being_restored?(%BackupJob{id: id}),
    do: RestoreRun.in_flight_backup_ids() |> where([r], r.backup_job_id == ^id) |> Repo.exists?()

  defp lists_mounts(%{"mounts" => [_ | _]}), do: :ok
  defp lists_mounts(_manifest), do: {:error, :no_mounts_recorded}

  defp no_restore_in_flight(deployment_id) do
    in_flight? =
      RestoreRun
      |> join(:inner, [r], b in assoc(r, :backup_job))
      |> where([r, b], b.deployment_id == ^deployment_id and r.status in [:pending, :running])
      |> Repo.exists?()

    if in_flight?, do: {:error, :restore_in_flight}, else: :ok
  end

  @doc "The paths in the app that restoring `job` replaces."
  def restore_paths(%BackupJob{manifest: %{"mounts" => mounts}}),
    do: Enum.map(mounts, & &1["path"])

  def restore_paths(%BackupJob{}), do: []

  def list_pending_restores do
    RestoreRun
    |> where(status: :pending)
    |> order_by(:id)
    |> preload(backup_job: [deployment: [:tenant, :app_template]])
    |> Repo.all()
  end

  @doc "Moves a `:pending` restore to `:running` for one caller, as `start_backup/1` does."
  def start_restore(%RestoreRun{id: id, backup_job: job}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    query = from(r in RestoreRun, where: r.id == ^id and r.status == :pending, select: r)

    case Repo.update_all(query, set: [status: :running, started_at: now, updated_at: naive_now()]) do
      {1, [running]} -> announce_restore({:ok, %{running | backup_job: job}}, job.deployment_id)
      {0, []} -> {:error, :not_pending}
    end
  end

  @doc """
  Puts a backup back into the app, for a restore `start_restore/1` has just given the
  caller. See `Homelab.Backups.Restore`.
  """
  def run_restore(%RestoreRun{status: :running, backup_job: job} = restore) do
    case attempt_restore(job) do
      :ok ->
        result = end_restore(restore, :completed, nil)

        ActivityLog.info(
          "backups",
          "#{deployment_label(job.deployment)} restored from a backup",
          %{
            deployment_id: job.deployment_id
          }
        )

        result

      {:error, {:busy, _by} = reason} ->
        if waited_out?(DateTime.from_naive!(restore.inserted_at, "Etc/UTC")),
          do: fail_restore(restore, reason),
          else: wait_to_restore(restore)

      {:error, reason} ->
        fail_restore(restore, reason)
    end
  end

  defp wait_to_restore(restore) do
    {:ok, restore} =
      restore
      |> Ecto.Changeset.change(status: :pending, started_at: nil)
      |> Repo.update()
      |> announce_restore(restore.backup_job.deployment_id)

    {:waiting, restore}
  end

  defp fail_restore(%RestoreRun{backup_job: %{deployment: deployment}} = restore, reason) do
    result = end_restore(restore, :failed, Failure.to_message(reason))
    %{summary: summary} = Failure.describe(reason)
    label = deployment_label(deployment)

    ActivityLog.error("backups", "Restoring #{label} failed: #{summary}", %{
      deployment_id: deployment.id,
      reason: inspect(reason)
    })

    notify_admins(deployment, "Restore failed: #{label}", summary)
    result
  end

  defp end_restore(restore, status, error_message) do
    restore
    |> Ecto.Changeset.change(
      status: status,
      completed_at: DateTime.utc_now() |> DateTime.truncate(:second),
      error_message: error_message
    )
    |> Repo.update()
    |> announce_restore(restore.backup_job.deployment_id)
  end

  defp announce_restore({:ok, _restore} = result, deployment_id) do
    :ok = announce_job_change(deployment_id)
    result
  end

  defp announce_restore({:error, _changeset} = result, _deployment_id), do: result

  defp attempt_restore(%BackupJob{deployment: deployment} = job) do
    with {:ok, manifest} <- archive_manifest(job),
         :ok <- lists_mounts(manifest),
         {:ok, target, config} <- destination_of(job),
         {:ok, read} <- Restore.reader(manifest, target, config) do
      held(deployment, :restore, &replace(&1, deployment, manifest, read))
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, {:exited, reason}}
  end

  defp replace(hold, deployment, manifest, read) do
    with :ok <- Hold.check_pausable(hold),
         paths = Enum.map(manifest["mounts"], & &1["path"]),
         {:ok, plan} <- Contents.plan(deployment, &Hold.track_helper(hold, &1), paths),
         {:ok, pairs} <- Restore.match(manifest, plan),
         {:ok, hold} <- Hold.pause(hold),
         :ok <- Restore.check_not_in_use(pairs) do
      Restore.replace(hold, pairs, read)
    end
  end

  # An archive is read back from the kind of destination it was written to.
  defp destination_of(%BackupJob{target_kind: kind}) do
    with {:ok, target} <- TargetConfig.module_for(kind),
         {:ok, configured, config} <- Destination.current() do
      if configured == target,
        do: {:ok, target, config},
        else: {:error, {:written_elsewhere, target.display_name()}}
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
         {:ok, target, config} <- destination_of(job) do
      Archive.verify(manifest, target, config)
    end
  end

  # Rows written by the restic provider have no manifest, so there is nothing to read
  # them back with. Saying so beats a decode error from deep inside the archive reader.
  defp archive_manifest(%BackupJob{manifest: manifest}) when is_map(manifest) and manifest != %{},
    do: {:ok, manifest}

  defp archive_manifest(%BackupJob{}), do: {:error, :no_archive_manifest}
end
