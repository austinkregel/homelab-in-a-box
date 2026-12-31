defmodule Homelab.Backups.Instance do
  @moduledoc """
  Backups of HIAB itself: its database and the key that opens the passwords in it.

  With the recovery key and the destination, one of these is enough to bring every space,
  app and setting back on another machine (`Homelab.Backups.Instance.Restore`). What the
  apps themselves keep is in their own backups (`Homelab.Backups`).

  A run dumps the database with HIAB up (`Homelab.Backups.Instance.PostgresTools`), and
  writes it to the destination the operator chose as one encrypted archive
  (`Homelab.Backups.Archive`, `Homelab.Backups.Instance.Bundle`) under the bundle key, with
  its manifest beside it (`Homelab.Backups.StoredManifest`).

  Not in it:

    * the metric samples behind the charts, which are most of the database's size;
    * the recovery key, which opens the archive;
    * the password of the Postgres HIAB runs, which a new install makes for itself, and
      the break-glass token, which works once;
    * Oban's database, which holds queued jobs.

  Runs go through `Homelab.Services.BackupScheduler` beside the apps'.
  """

  import Ecto.Query

  alias Homelab.Accounts
  alias Homelab.Backups
  alias Homelab.Backups.Archive
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.Destination
  alias Homelab.Backups.Failure
  alias Homelab.Backups.Instance.{Backup, Bundle, Database, PostgresTools, Schedule}
  alias Homelab.Backups.Keys
  alias Homelab.Backups.Retention
  alias Homelab.Backups.StoredManifest
  alias Homelab.Backups.TargetConfig
  alias Homelab.Backups.Unfinished
  alias Homelab.Deployments.Deployment
  alias Homelab.Docker.HelperContainer
  alias Homelab.Repo
  alias Homelab.Services.ActivityLog
  alias Homelab.Settings

  # Archives are named `<service>/<timestamp>`, and no service's name starts with `_`.
  @prefix "_homelab/"

  # The dump is small, so its frames are: a run then holds about 25 MB beside whatever an
  # app's backup holds. S3 takes no part smaller than 5 MiB but the last.
  @frame_size 8 * 1024 * 1024

  @settings_path "/settings?section=backups"

  # The field of a manifest with the id of the newest app the dump has, 0 without any.
  @newest_app "newest_app"

  # -- what is at the destination --

  @doc "Whether the object `key` at a destination is part of a backup of HIAB itself."
  def object?(key), do: String.starts_with?(key, @prefix)

  @doc """
  The backups at a destination, newest first: each one's manifest, or
  `{:unreadable, key, reason}` for an archive whose manifest cannot be read with
  `recovery_key`. An archive without a manifest is a run that has not ended, so it is not one
  of them.
  """
  @spec stored(module(), map(), binary()) ::
          {:ok, [map() | {:unreadable, String.t(), term()}]} | {:error, term()}
  def stored(target, config, recovery_key) do
    with {:ok, objects} <- target.list(config, @prefix) do
      {:ok,
       for %{manifest_bytes: bytes} = archive when bytes != nil <-
             objects |> StoredManifest.archives() |> Enum.sort_by(& &1.key, :desc) do
         case StoredManifest.read(target, config, archive, recovery_key) do
           {:ok, manifest} -> manifest
           {:error, reason} -> {:unreadable, archive.key, reason}
         end
       end}
    end
  end

  # -- the schedule --

  @doc """
  Whether HIAB can back itself up: a destination is chosen, and the recovery key in use is
  the one the operator has confirmed is stored off this machine (`Keys.confirmed/0`).
  Without the key no backup can be read.
  """
  @spec ready() ::
          :ok
          | {:error,
             :no_target_configured
             | :recovery_key_not_stored
             | :recovery_key_confirm_again
             | :recovery_key_missing
             | {:recovery_key_unreadable, atom()}}
  def ready do
    with :ok <- destination_chosen(),
         {:ok, _key} <- Keys.confirmed(),
         do: :ok
  end

  defp destination_chosen do
    case TargetConfig.resolve() do
      {:error, :no_target_configured} = error -> error
      _chosen -> :ok
    end
  end

  # Whether the schedule applies. A key that was confirmed and is gone, or is another one
  # now, has to fail the scheduled run, which tells the administrators, and not end the
  # schedule without a word.
  defp in_effect?(%Schedule{enabled: enabled?}),
    do: enabled? and destination_chosen() == :ok and Keys.ever_confirmed?()

  @asked_again "backup_recovery_key_asked_again"

  @doc """
  Notifies the administrators, once, when HIAB backs up nothing of its own because the
  confirmation of the recovery key has to be given again (`Keys.confirmed/0`). Such a
  schedule is not in effect, so no failed run says it.
  """
  @spec ask_to_confirm_again() :: :ok
  def ask_to_confirm_again do
    if schedule().enabled and ready() == {:error, :recovery_key_confirm_again} and
         Settings.get(@asked_again) == nil and Accounts.list_admins() != [] do
      :ok =
        Backups.notify_admins_at(
          @settings_path,
          "HIAB is not backing itself up",
          "It starts when you confirm the recovery key once more. Compare it with the one you " <>
            "stored, then confirm it, under Settings → Backups."
        )

      {:ok, _setting} = Settings.set(@asked_again, "true", category: "backups")
    end

    :ok
  end

  @doc "The daily schedule."
  @spec schedule() :: Schedule.t()
  def schedule, do: Repo.one!(Schedule)

  @doc """
  When the schedule next runs, or nil while it is off, has no destination, or no recovery
  key was ever confirmed.
  """
  @spec next_run_at(Schedule.t(), DateTime.t()) :: DateTime.t() | nil
  def next_run_at(%Schedule{next_run_at: next} = schedule, now),
    do: if(in_effect?(schedule), do: next || Schedule.next_slot(schedule, now))

  @doc "Turns the schedule on or off, and sets its UTC time of day."
  def put_schedule(attrs) do
    with {:ok, schedule} <- schedule() |> Schedule.changeset(attrs) |> Repo.update() do
      :ok = announce_change()
      {:ok, schedule}
    end
  end

  @doc """
  Queues the scheduled run whose slot has come, and moves the schedule to its next slot.
  A schedule whose slots passed while HIAB was down is taken once.

  A schedule that has only just come into effect gets its first slot here, and one that no
  longer is loses the slot it had.

  Returns the queued backup, or nil.
  """
  @spec take_due_slot(DateTime.t()) :: Backup.t() | nil
  def take_due_slot(%DateTime{} = now) do
    %Schedule{next_run_at: slot} = schedule = schedule()

    cond do
      not in_effect?(schedule) ->
        if slot, do: move_slot(schedule, nil)
        nil

      is_nil(slot) ->
        move_slot(schedule, Schedule.next_slot(schedule, now))
        nil

      DateTime.compare(slot, now) == :gt ->
        nil

      move_slot(schedule, Schedule.next_slot(schedule, now)) ->
        queue_scheduled(slot)

      true ->
        nil
    end
  end

  # Whether the slot was still the one read: a save can have changed the schedule since.
  defp move_slot(%Schedule{id: id, next_run_at: from}, to) do
    {count, _} =
      Schedule
      |> where([s], s.id == ^id and fragment("? IS NOT DISTINCT FROM ?", s.next_run_at, ^from))
      |> Repo.update_all(set: [next_run_at: to, updated_at: naive_now()])

    count == 1
  end

  defp queue_scheduled(slot) do
    case queue(%Backup{trigger: :scheduled, scheduled_at: slot}) do
      {:ok, backup} ->
        backup

      {:error, :in_flight} ->
        ActivityLog.warn(
          "backups",
          "Scheduled backup of HIAB skipped: one was already queued or running"
        )

        nil
    end
  end

  # -- whether HIAB is protected --

  # Two of the daily slots.
  @fresh_seconds 48 * 60 * 60

  @typedoc """
  What keeps HIAB from being protected:

    * what `ready/0` says, or `{:destination_incomplete, reason}`;
    * `:last_run_failed`, or `:never_completed`;
    * `{:elsewhere, place}` - the newest backup is not at the destination that is
      configured now, but at `place`;
    * `:archive_missing` - it is not at the destination any more;
    * `:archive_damaged` - it is not the size there that it was written with;
    * `:manifest_missing` - its manifest is not beside it, and could not be written again;
    * `:unchecked` - the destination could not be asked whether it is;
    * `:under_another_key` - it was made under another recovery key than the confirmed one;
    * `:too_old` - the schedule is on, and it is more than 48 hours old;
    * `:schedule_off`.
  """
  @type unprotected :: term()

  @doc """
  Whether losing this machine now would be all right: there is a recent backup where the
  operator would look for it, the key they stored opens it, and another one is coming.
  Whether it is still there is from when `Homelab.Backups.Inventory` last looked.
  """
  @spec protection(DateTime.t()) :: :protected | {:unprotected, unprotected()}
  def protection(%DateTime{} = now) do
    with :ok <- ready(),
         {:ok, config} <- destination(),
         {:ok, backup} <- newest_good(),
         :ok <- stored_at(backup, TargetConfig.place(config)),
         :ok <- still_there(backup),
         :ok <- under_confirmed_key(backup),
         :ok <- recent(backup, schedule(), now) do
      :protected
    else
      {:error, reason} -> {:unprotected, reason}
    end
  end

  defp destination do
    case TargetConfig.resolve() do
      {:ok, _target, config} -> {:ok, config}
      {:error, reason} -> {:error, {:destination_incomplete, reason}}
    end
  end

  defp newest_good do
    case {last_failure(), last_completed()} do
      {%Backup{}, _} -> {:error, :last_run_failed}
      {nil, nil} -> {:error, :never_completed}
      {nil, backup} -> {:ok, backup}
    end
  end

  defp stored_at(%Backup{destination: place}, place), do: :ok
  defp stored_at(%Backup{destination: other}, _place), do: {:error, {:elsewhere, other}}

  defp still_there(%Backup{archive_state: :present}), do: :ok
  defp still_there(%Backup{archive_state: :missing}), do: {:error, :archive_missing}
  defp still_there(%Backup{archive_state: :damaged}), do: {:error, :archive_damaged}
  defp still_there(%Backup{archive_state: :no_manifest}), do: {:error, :manifest_missing}
  defp still_there(%Backup{archive_state: :other_key}), do: {:error, :under_another_key}
  defp still_there(%Backup{archive_state: :unchecked}), do: {:error, :unchecked}

  defp under_confirmed_key(%Backup{manifest: %{"key_fingerprint" => sealed_under}}) do
    with {:ok, key} <- Keys.confirmed() do
      if Keys.fingerprint_of(Keys.bundle_key(key)) == sealed_under,
        do: :ok,
        else: {:error, :under_another_key}
    end
  end

  defp recent(_backup, %Schedule{enabled: false}, _now), do: {:error, :schedule_off}

  defp recent(%Backup{completed_at: at}, _schedule, now) do
    if DateTime.diff(now, at) > @fresh_seconds, do: {:error, :too_old}, else: :ok
  end

  # -- runs --

  @doc """
  Asks for a backup now. `Homelab.Services.BackupScheduler` runs it. Refused while HIAB is
  not `ready/0`, for that reason, and with `:in_flight` while one is waiting or running.
  """
  @spec request_backup() :: {:ok, Backup.t()} | {:error, term()}
  def request_backup do
    with :ok <- ready(), do: queue(%Backup{trigger: :manual, scheduled_at: now()})
  end

  @doc """
  Queues a backup when an app has one that the newest of HIAB does not know the app of.
  After losing the machine there would be nothing to restore that one into until the day's
  scheduled backup of HIAB had run. Only while the schedule is on and HIAB is `ready/0`.

  It goes after the apps' that are due, as a scheduled one does, so that several new apps
  make one. One that is waiting already does for all of them, and what an app added while it
  runs misses is queued when it ends.
  """
  @spec queue_for_new_apps() :: :ok
  def queue_for_new_apps do
    with true <- in_effect?(schedule()),
         :ok <- ready(),
         [_ | _] = apps <- apps_not_in_newest(),
         {:ok, _queued} <- queue(%Backup{trigger: :scheduled, scheduled_at: now()}) do
      ActivityLog.info(
        "backups",
        "Backup of HIAB queued: the last one does not have #{Enum.join(apps, ", ")}"
      )
    end

    :ok
  end

  # Which apps a dump has is told by their ids, which grow whatever the clock says. The time an
  # app was added can be ahead of now, and every backup would then seem to be from before it.
  defp apps_not_in_newest do
    backed_up =
      from d in Deployment,
        join: t in assoc(d, :app_template),
        where:
          d.id in subquery(
            from b in BackupJob,
              where: b.status == :completed and not is_nil(b.archive_key),
              select: b.deployment_id
          ),
        order_by: t.name,
        select: t.name

    case newest_to_restore() do
      nil -> Repo.all(backed_up)
      %Backup{manifest: %{@newest_app => id}} -> backed_up |> where([d], d.id > ^id) |> Repo.all()
      # One from before the manifest said it.
      %Backup{started_at: at} -> backed_up |> where([d], d.inserted_at >= ^at) |> Repo.all()
    end
  end

  # nil too when the destination has none of them.
  defp newest_to_restore do
    case destination() do
      {:ok, config} ->
        Backup
        |> where([b], b.status == :completed and b.archive_state in [:present, :unchecked])
        |> where(destination: ^TargetConfig.place(config))
        |> newest()

      {:error, _incomplete} ->
        nil
    end
  end

  # The table takes one waiting or running backup.
  defp queue(backup) do
    case Repo.insert!(backup, on_conflict: :nothing) do
      %Backup{id: nil} ->
        {:error, :in_flight}

      queued ->
        :ok = announce_change()
        {:ok, queued}
    end
  end

  @doc "The newest run, whatever became of it, or nil."
  def last_run, do: newest(Backup)

  @doc "The newest backup that completed, or nil."
  def last_completed, do: Backup |> where(status: :completed) |> newest()

  @doc "The newest run that ended, if it failed, or nil."
  def last_failure do
    case Backup |> where([b], b.status in [:completed, :failed]) |> newest() do
      %Backup{status: :failed} = failed -> failed
      _ -> nil
    end
  end

  @doc "`:pending` or `:running` while a backup is waiting or running, or nil."
  @spec in_flight() :: :pending | :running | nil
  def in_flight do
    Backup
    |> where([b], b.status in [:pending, :running])
    |> select([b], b.status)
    |> Repo.one()
  end

  defp newest(query), do: query |> order_by(desc: :id) |> limit(1) |> Repo.one()

  @doc "The backups waiting to run."
  def list_pending, do: Backup |> where(status: :pending) |> Repo.all()

  @doc """
  Every change to a backup of HIAB or to its schedule is announced here as
  `:instance_backup_changed`.
  """
  def topic, do: "backups:instance"

  @doc "Announces it. For `Homelab.Backups.Inventory`, which writes these records too."
  def announce_change,
    do: Phoenix.PubSub.broadcast(Homelab.PubSub, topic(), :instance_backup_changed)

  @doc "Moves a `:pending` backup to `:running` for one caller, as `Backups.start_backup/1` does."
  def start_run(%Backup{id: id}) do
    query = from(b in Backup, where: b.id == ^id and b.status == :pending, select: b)

    case Repo.update_all(query,
           set: [status: :running, started_at: now(), updated_at: naive_now()]
         ) do
      {1, [running]} ->
        :ok = announce_change()
        {:ok, running}

      {0, []} ->
        {:error, :not_pending}
    end
  end

  @doc "Runs a backup `start_run/1` has just given the caller, and records how it ended."
  def run(%Backup{status: :running} = backup) do
    :ok = remove_left_helpers()
    :ok = Unfinished.discard_left(Backup)

    case attempt(backup) do
      {:ok, manifest, where} ->
        {:ok, completed} = complete(backup, manifest, where)
        ActivityLog.info("backups", "Backup of HIAB completed", %{instance_backup_id: backup.id})
        if completed.trigger == :scheduled, do: prune()
        :ok = queue_for_new_apps()
        {:ok, completed}

      {:error, reason} ->
        {:ok, failed} = finish(backup, status: :failed, error_message: Failure.to_message(reason))
        announce_failure(backup, reason)
        :ok = Unfinished.discard(backup)
        {:ok, failed}
    end
  end

  defp attempt(backup) do
    with {:ok, target, config} <- Destination.claim(),
         {:ok, recovery_key} <- Keys.confirmed(),
         {:ok, server} <- Database.server(),
         {:ok, helper} <-
           PostgresTools.create(Database.connection(), server.major, "instance-backup") do
      try do
        :ok = track_helper(backup, helper)
        # Before the dump, which has at least the apps up to this one.
        newest_app = Repo.aggregate(Deployment, :max, :id) || 0

        with :ok <- PostgresTools.dump(helper, Database.own_tables()),
             about = Map.put(about(server), @newest_app, newest_app),
             {:ok, manifest} <- archive(backup, about, helper, target, config, recovery_key) do
          {:ok, manifest, target_kind: target.kind(), destination: TargetConfig.place(config)}
        end
      after
        remove_helper(%{backup | helper_id: helper})
      end
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, {:exited, reason}}
  end

  defp archive(backup, about, helper, target, config, recovery_key) do
    key = Archive.new_key(@prefix, backup.id)
    source = Bundle.source(about, secret_key_base(), PostgresTools.source(helper))

    options = [
      master_key: Keys.bundle_key(recovery_key),
      frame_size: @frame_size,
      compression: :gzip,
      read_at_once: true
    ]

    # The manifest is what makes it a backup, so it is written last and removed first.
    :ok = Unfinished.note(backup, target, config, [StoredManifest.key(key), key])

    with {:ok, archive} <- Archive.create(source, target, config, key, options),
         said = Map.take(about, ["created_at", "hiab_version", @newest_app]),
         manifest = StoredManifest.new(archive, said),
         :ok <- StoredManifest.write(target, config, manifest, recovery_key) do
      {:ok, manifest}
    end
  end

  defp about(server) do
    Map.merge(StoredManifest.about(now()), %{
      "migrations" => Database.migrations(),
      "postgres_major" => server.major
    })
  end

  @doc "The key that opens the passwords in HIAB's database."
  @spec secret_key_base() :: String.t()
  def secret_key_base,
    do: Application.fetch_env!(:homelab, HomelabWeb.Endpoint)[:secret_key_base]

  defp complete(backup, manifest, where) do
    finish(
      backup,
      [
        status: :completed,
        size_bytes: manifest["plaintext_bytes"],
        archive_key: manifest["key"],
        manifest: manifest,
        archive_state: :present,
        unfinished: nil
      ] ++ where
    )
  end

  defp finish(%Backup{id: id}, changes) do
    changes = changes ++ [completed_at: now(), updated_at: naive_now()]
    query = from(b in Backup, where: b.id == ^id and b.status == :running, select: b)
    {1, [finished]} = Repo.update_all(query, set: changes)
    announce_finished(finished)
    {:ok, finished}
  end

  defp announce_finished(%Backup{} = backup) do
    :telemetry.execute([:homelab, :backup, :finished], %{count: 1}, %{
      status: backup.status,
      instance_backup_id: backup.id
    })

    :ok = announce_change()
  end

  defp announce_failure(backup, reason) do
    %{summary: summary} = Failure.describe(reason)

    ActivityLog.error("backups", "Backup of HIAB failed: #{summary}", %{
      instance_backup_id: backup.id,
      reason: inspect(reason)
    })

    :ok = Backups.notify_admins_at(@settings_path, "Backup failed: HIAB", summary)
  end

  # -- runs that ended without saying how --

  @doc "`Backups.fail_abandoned_run/2` for a backup of HIAB."
  def fail_abandoned_run(id, reason) do
    case fail_running(where(Backup, id: ^id), {:runner_exited, reason}) do
      [backup] -> {:ok, backup}
      [] -> {:error, :not_running}
    end
  end

  @doc "`Backups.fail_interrupted_runs/0` for backups of HIAB."
  def fail_interrupted_runs, do: fail_running(Backup, :interrupted_by_restart)

  @doc """
  Says on the activity feed that a run crashed without failing its backup: `:before_start`,
  so it is still waiting, or `:after_outcome`, so what follows a recorded outcome (the
  entry, the notifications, deleting surplus backups) may not have been done.
  """
  @spec report_run_crash(Backup.t(), :before_start | :after_outcome, term()) :: :ok
  def report_run_crash(%Backup{id: id}, stage, reason) do
    message =
      case stage do
        :before_start -> "A run of the backup of HIAB stopped before it started"
        :after_outcome -> "The backup of HIAB ended, but what follows it failed"
      end

    {:ok, _pid} =
      Task.Supervisor.start_child(Homelab.Backups.RunSupervisor, fn ->
        ActivityLog.error("backups", "#{message}: #{Backups.exit_message(reason)}", %{
          instance_backup_id: id,
          reason: inspect(reason)
        })
      end)

    :ok
  end

  # Called by the scheduler, which a raise here would take down with every run in flight,
  # so what can fail is done in a task.
  defp fail_running(query, reason) do
    {_count, failed} =
      query
      |> where(status: :running)
      |> select([b], b)
      |> Repo.update_all(
        set: [
          status: :failed,
          completed_at: now(),
          error_message: Failure.to_message(reason),
          updated_at: naive_now()
        ]
      )

    for backup <- failed do
      announce_finished(backup)

      {:ok, _pid} =
        Task.Supervisor.start_child(Homelab.Backups.RunSupervisor, fn ->
          announce_failure(backup, reason)
          remove_helper(backup)
          Unfinished.discard(backup)
        end)
    end

    failed
  end

  defp track_helper(%Backup{id: id}, helper) do
    {1, _} = Backup |> where(id: ^id) |> Repo.update_all(set: [helper_id: helper])
    :ok
  end

  # The container holds a copy of the database, so one that could not be removed is tried
  # again before the next run.
  defp remove_left_helpers do
    Backup
    |> where([b], not is_nil(b.helper_id) and b.status in [:completed, :failed])
    |> Repo.all()
    |> Enum.each(&remove_helper/1)
  end

  defp remove_helper(%Backup{helper_id: nil}), do: :ok

  defp remove_helper(%Backup{id: id, helper_id: helper}) do
    case HelperContainer.remove(helper) do
      :ok ->
        Backup |> where(id: ^id) |> Repo.update_all(set: [helper_id: nil])
        :ok

      {:error, reason} ->
        ActivityLog.error(
          "backups",
          "A container with a copy of HIAB's database could not be removed. " <>
            "The next backup of HIAB tries again.",
          %{container: helper, reason: inspect(reason)}
        )

        :ok
    end
  end

  # -- retention --

  @doc """
  Deletes surplus scheduled backups, by the counts and rules apps' are kept by
  (`Homelab.Backups.Retention`). Returns each deletion's outcome.
  """
  def prune do
    {_keep, surplus} =
      Backup
      |> where([b], b.trigger == :scheduled and b.status == :completed)
      |> where([b], is_nil(b.prune_blocked))
      |> Repo.all()
      |> Retention.partition(Retention.keep_counts())

    Enum.map(surplus, &delete/1)
  end

  defp delete(%Backup{} = backup) do
    case Retention.delete_archive(backup) do
      :ok ->
        Repo.delete!(backup)
        :ok = announce_change()
        {:deleted, backup}

      {:blocked, message} ->
        Backup |> where(id: ^backup.id) |> Repo.update_all(set: [prune_blocked: message])

        announce_kept(
          backup,
          "Backup kept: HIAB",
          "Retention can't delete the backup of HIAB from #{stamp(backup)}. #{message}"
        )

        {:blocked, backup}

      {:error, reason} ->
        announce_kept(
          backup,
          "Backup not deleted: HIAB",
          "Deleting the backup of HIAB from #{stamp(backup)} failed: #{inspect(reason)}"
        )

        {:failed, backup, reason}
    end
  end

  defp announce_kept(backup, title, summary) do
    ActivityLog.error("backups", summary, %{instance_backup_id: backup.id})
    :ok = Backups.notify_admins_at(@settings_path, title, summary)
  end

  defp stamp(backup), do: Calendar.strftime(backup.completed_at, "%Y-%m-%d %H:%M UTC")

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp naive_now, do: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
end
