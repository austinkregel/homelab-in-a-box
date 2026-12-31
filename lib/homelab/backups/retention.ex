defmodule Homelab.Backups.Retention do
  @moduledoc """
  Deletes a deployment's surplus scheduled backups: its archive at the destination, then
  its record.

  Only a deployment whose schedule is on is pruned, and only its completed runs that the
  schedule started (`trigger: :scheduled`). A run started by hand is never deleted here.

  Of those runs it keeps, by completion time in UTC:

    * the newest in each calendar day, for the most recent `daily` days that have one;
    * the newest in each ISO week (Monday to Sunday), for the most recent `weekly` weeks
      that have one.

  A run kept by either is kept. Counting days and weeks that have a run, rather than
  days back from today, means a schedule that stopped running for a while never deletes
  every backup it made.

  A deletion that fails keeps the record and is reported on the activity feed and to
  every administrator; the next pass tries again. A run whose archive the configured
  destination does not hold (the destination changed kind since it was written, or the
  archive is not there) is marked with `prune_blocked`, reported once, and left alone
  from then on.
  """

  import Ecto.Query

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.BackupSchedule
  alias Homelab.Backups.RestoreRun
  alias Homelab.Backups.TargetConfig
  alias Homelab.Repo
  alias Homelab.Services.ActivityLog

  @daily_key "backup_keep_daily"
  @weekly_key "backup_keep_weekly"
  @default_daily 7
  @default_weekly 4

  @doc "The setting keys the two counts are stored under."
  def settings_keys, do: %{daily: @daily_key, weekly: @weekly_key}

  @doc "The counts in force: the stored settings, or 7 daily and 4 weekly when unset."
  def keep_counts do
    %{
      daily: read_count(@daily_key, @default_daily, 1),
      weekly: read_count(@weekly_key, @default_weekly, 0)
    }
  end

  @doc """
  Parses a submitted count. `:daily` must be at least 1 and `:weekly` at least 0, where
  0 keeps no weekly backups.
  """
  def parse_count(kind, value) when kind in [:daily, :weekly] and is_binary(value) do
    minimum = minimum(kind)

    case Integer.parse(String.trim(value)) do
      {count, ""} when count >= minimum -> {:ok, count}
      _ -> {:error, "must be a whole number of at least #{minimum}"}
    end
  end

  defp minimum(:daily), do: 1
  defp minimum(:weekly), do: 0

  defp read_count(key, default, minimum) do
    case Homelab.Settings.get(key) do
      nil ->
        default

      stored ->
        case Integer.parse(stored) do
          {count, ""} when count >= minimum ->
            count

          _ ->
            raise ArgumentError,
                  "setting #{key} is #{inspect(stored)}, not a whole number of at least #{minimum}"
        end
    end
  end

  @doc """
  Which of `jobs` to keep and which to delete under `counts`. `jobs` are one deployment's
  completed scheduled runs.
  """
  def partition(jobs, %{daily: daily, weekly: weekly}) do
    newest_first =
      Enum.sort_by(jobs, &{DateTime.to_unix(&1.completed_at), &1.id}, :desc)

    kept =
      MapSet.union(
        newest_per(newest_first, daily, &DateTime.to_date(&1.completed_at)),
        newest_per(newest_first, weekly, &(&1.completed_at |> DateTime.to_date() |> iso_week()))
      )

    Enum.split_with(newest_first, &MapSet.member?(kept, &1.id))
  end

  defp iso_week(date), do: :calendar.iso_week_number(Date.to_erl(date))

  # The ids of the newest job in each of the first `count` buckets, newest first.
  defp newest_per(newest_first, count, bucket) do
    newest_first
    |> Enum.uniq_by(bucket)
    |> Enum.take(count)
    |> MapSet.new(& &1.id)
  end

  @doc """
  Prunes one deployment, when its schedule is on. Returns `:not_scheduled`, or each
  deletion's outcome: `{:deleted, job}`, `{:failed, job, reason}` or `{:blocked, job}`.
  """
  def prune(deployment_id) do
    case Repo.get_by(BackupSchedule, deployment_id: deployment_id) do
      %BackupSchedule{enabled: true} ->
        {_keep, surplus} =
          deployment_id
          |> prunable_jobs()
          |> partition(keep_counts())

        Enum.map(surplus, &delete/1)

      _ ->
        :not_scheduled
    end
  end

  # A backup being restored is read twice over the length of the restore.
  defp prunable_jobs(deployment_id) do
    BackupJob
    |> where([b], b.id not in subquery(RestoreRun.in_flight_backup_ids()))
    |> where(
      [b],
      b.deployment_id == ^deployment_id and b.trigger == :scheduled and
        b.status == :completed and is_nil(b.prune_blocked)
    )
    |> preload(deployment: [:app_template])
    |> Repo.all()
  end

  defp delete(%BackupJob{} = job) do
    case delete_archive(job) do
      :ok ->
        case Backups.delete_backup_job(job) do
          {:ok, deleted} -> {:deleted, deleted}
          {:error, changeset} -> fail(job, {:record_not_deleted, changeset.errors})
        end

      {:blocked, message} ->
        block(job, message)

      {:error, reason} ->
        fail(job, reason)
    end
  end

  @doc """
  Deletes a backup's archive from the configured destination, and before it whatever is
  stored `beside` it, given as keys. `{:blocked, message}` when the destination does not
  hold the archive.
  """
  @spec delete_archive(%{archive_key: String.t() | nil, target_kind: String.t() | nil}, [
          String.t()
        ]) :: :ok | {:blocked, String.t()} | {:error, term()}
  def delete_archive(backup, beside \\ [])

  def delete_archive(%{archive_key: nil}, _beside),
    do: {:blocked, "This backup recorded no archive, so there is nothing to delete."}

  def delete_archive(%{archive_key: key, target_kind: kind}, beside) do
    with {:ok, target, config} <- TargetConfig.resolve(),
         :ok <- same_kind(target.kind(), kind, target),
         :ok <- present(target, config, key) do
      delete_objects(target, config, beside ++ [key])
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, {:exited, reason}}
  end

  defp delete_objects(_target, _config, []), do: :ok

  defp delete_objects(target, config, [key | rest]) do
    with :ok <- target.delete(config, key), do: delete_objects(target, config, rest)
  end

  defp same_kind(kind, kind, _target), do: :ok

  defp same_kind(_configured, written, target) do
    {:blocked,
     "It was written to #{kind_name(written)}, and the destination is now #{target.display_name()}."}
  end

  defp kind_name(kind) do
    case TargetConfig.module_for(kind) do
      {:ok, module} -> module.display_name()
      {:error, _} -> inspect(kind)
    end
  end

  defp present(target, config, key) do
    case target.stat(config, key) do
      {:ok, _meta} ->
        :ok

      {:error, {:not_found, _key}} ->
        {:blocked, not_at_destination(target)}

      {:error, {:not_found, _key, :enoent}} ->
        {:blocked, not_at_destination(target)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp not_at_destination(target),
    do: "Its archive is not at the configured destination (#{target.display_name()})."

  defp block(job, message) do
    {1, _} =
      BackupJob
      |> where([b], b.id == ^job.id)
      |> Repo.update_all(set: [prune_blocked: message])

    label = Backups.deployment_label(job.deployment)
    summary = "Retention can't delete the backup of #{label} from #{stamp(job)}. #{message}"

    ActivityLog.error("backups", summary, %{deployment_id: job.deployment_id, job_id: job.id})
    :ok = Backups.notify_admins(job.deployment, "Backup kept: #{label}", summary)
    :ok = Backups.announce_job_change(job.deployment_id)

    {:blocked, %{job | prune_blocked: message}}
  end

  defp fail(job, reason) do
    label = Backups.deployment_label(job.deployment)
    summary = "Deleting the backup of #{label} from #{stamp(job)} failed: #{inspect(reason)}"

    ActivityLog.error("backups", summary, %{
      deployment_id: job.deployment_id,
      job_id: job.id,
      reason: inspect(reason)
    })

    :ok = Backups.notify_admins(job.deployment, "Backup not deleted: #{label}", summary)

    {:failed, job, reason}
  end

  defp stamp(job), do: Calendar.strftime(job.completed_at, "%Y-%m-%d %H:%M UTC")
end
