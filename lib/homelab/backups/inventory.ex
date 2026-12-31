defmodule Homelab.Backups.Inventory do
  @moduledoc """
  Compares what HIAB has recorded about its backups with what is at the destination.

  A record says that an archive was written, and not that it is still there: the disk can
  be another one, the destination can have been changed, and somebody can have deleted it.
  And an archive can be there without a record: a HIAB that was restored from its own backup
  knows nothing of what was backed up after it.

  `look/0` lists the destination once and

    * notes on every completed backup whether its archive is there (`archive_state`);
    * records the archives that have a manifest and no record, each under the app it is of
      (`Homelab.Backups.Origin`). Retention never deletes those: HIAB cannot tell whether
      another one still uses them;
    * stores the manifest of a backup that was made before manifests were stored beside the
      archives, so that it can be read when this database is gone.

  It runs when HIAB starts and every hour (`Homelab.Services.BackupScheduler`), and when a
  page that shows backups is opened. When the destination cannot be listed, whether the
  archives are there is not known, and is noted as that.
  """

  import Ecto.Query

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.Destination
  alias Homelab.Backups.ForgottenArchive
  alias Homelab.Backups.Instance
  alias Homelab.Backups.Keys
  alias Homelab.Backups.Origin
  alias Homelab.Backups.StoredManifest
  alias Homelab.Backups.TargetConfig
  alias Homelab.Repo
  alias Homelab.Services.ActivityLog

  require Logger

  @found "HIAB found it at the destination, with no record of having made it."

  @typedoc """
  An archive at the destination:

    * `:recorded` - a backup in the history has it, or a run is writing it;
    * `:instance` - it is a backup of HIAB itself;
    * `:forgotten` - an operator deleted its record;
    * `:unmatched` - its manifest names an app this HIAB does not have (`names`);
    * `:other_key` - its manifest was signed under another recovery key than the one in use;
    * `:unreadable` - its manifest is damaged, or HIAB did not write it;
    * `:not_recorded` - the database did not take it;
    * `:no_manifest` - there is no record and no manifest, so nothing can open it.
  """
  @type archive :: %{
          key: String.t(),
          bytes: non_neg_integer(),
          state: atom(),
          names: Origin.names() | nil
        }

  @doc "Looks, and returns what is there."
  @spec look() :: {:ok, [map()]} | {:error, term()}
  def look do
    # Two at once would each record what they find.
    :global.trans({__MODULE__, self()}, &compare/0, [node()])
  end

  defp compare do
    # Read first: a backup that completes while the listing is read is not in either.
    recorded = recorded()

    case list() do
      {:ok, target, config, archives} ->
        if archives != [], do: mark_in_use(target, config)
        there = Map.new(archives, &{&1.key, &1})
        note(recorded, &if(at?(&1, target, config, there), do: :present, else: :missing))
        store_manifests(recorded, target, config, there)
        {:ok, classify(archives, target, config)}

      {:error, reason} ->
        note(recorded, fn _backup -> :unchecked end)
        {:error, reason}
    end
  end

  # The destination can be missing, unmounted or not answer. This is for pages that show
  # that, and must not take them down.
  defp list do
    with {:ok, target, config} <- Destination.current(),
         {:ok, objects} <- target.list(config, "") do
      {:ok, target, config, StoredManifest.archives(objects)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp mark_in_use(target, config) do
    with {:error, reason} <- Destination.mark_in_use(target, config),
         do: Logger.error("The backup folder could not be marked as one: #{inspect(reason)}")
  end

  # -- the records --

  defp recorded do
    apps =
      from b in BackupJob,
        where: b.status == :completed and not is_nil(b.archive_key),
        select: %{
          schema: BackupJob,
          id: b.id,
          deployment_id: b.deployment_id,
          key: b.archive_key,
          kind: b.target_kind,
          place: nil,
          state: b.archive_state,
          sealed_under: fragment("? ->> 'key_fingerprint'", b.manifest)
        }

    own =
      from b in Instance.Backup,
        where: b.status == :completed and not is_nil(b.archive_key),
        select: %{
          schema: Instance.Backup,
          id: b.id,
          key: b.archive_key,
          kind: b.target_kind,
          place: b.destination,
          state: b.archive_state
        }

    Repo.all(apps) ++ Repo.all(own)
  end

  defp at?(backup, target, config, there) do
    backup.kind == target.kind() and backup.place in [nil, TargetConfig.place(config)] and
      is_map_key(there, backup.key)
  end

  defp note(recorded, state_of) do
    changed =
      for backup <- recorded, state = state_of.(backup), state != backup.state do
        {{backup.schema, state}, backup}
      end

    for {{schema, state}, backups} <- Enum.group_by(changed, &elem(&1, 0), &elem(&1, 1)) do
      ids = Enum.map(backups, & &1.id)
      schema |> where([b], b.id in ^ids) |> Repo.update_all(set: [archive_state: state])
    end

    changed |> Enum.map(&elem(&1, 1)) |> announce()
  end

  defp announce(backups) do
    {apps, own} = Enum.split_with(backups, &(&1.schema == BackupJob))
    apps |> Enum.map(& &1.deployment_id) |> Backups.announce_checked()
    if own != [], do: Instance.announce_change()
    :ok
  end

  # -- manifests of backups from before they were stored --

  defp store_manifests(recorded, target, config, there) do
    with {:ok, key} <- Keys.current(),
         fingerprint = Keys.fingerprint_of(Keys.backup_master_key(key)),
         [_ | _] = without <-
           Enum.filter(recorded, fn backup ->
             backup.schema == BackupJob and backup.sealed_under == fingerprint and
               at?(backup, target, config, there) and is_nil(there[backup.key].manifest_bytes)
           end),
         {:error, reason} <- store_each(without, target, config, key) do
      ActivityLog.error(
        "backups",
        "The backups of apps from before this version cannot be read without this HIAB yet: " <>
          "what opens them could not be stored beside them. HIAB tries again.",
        %{backups: length(without), reason: inspect(reason)}
      )
    end

    :ok
  end

  defp store_each(backups, target, config, key) do
    Enum.reduce_while(backups, :ok, fn %{id: id}, :ok ->
      case store_manifest(Repo.get(BackupJob, id), target, config, key) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Deleted since.
  defp store_manifest(nil, _target, _config, _key), do: :ok

  defp store_manifest(job, target, config, key) do
    %{deployment: deployment} = Repo.preload(job, deployment: [:tenant, :app_template])
    about = Origin.about(job, deployment, job.completed_at)
    StoredManifest.write(target, config, Map.merge(job.manifest, about), key)
  end

  # -- the archives --

  defp classify(archives, target, config) do
    recorded = keys_in_use()
    forgotten = ForgottenArchive |> select([f], f.archive_key) |> Repo.all() |> MapSet.new()

    {known, unknown} =
      archives
      |> Enum.map(fn archive ->
        cond do
          Instance.object?(archive.key) -> Map.put(archive, :state, :instance)
          MapSet.member?(recorded, archive.key) -> Map.put(archive, :state, :recorded)
          MapSet.member?(forgotten, archive.key) -> Map.put(archive, :state, :forgotten)
          is_nil(archive.manifest_bytes) -> Map.put(archive, :state, :no_manifest)
          true -> archive
        end
      end)
      |> Enum.split_with(&is_map_key(&1, :state))

    # An archive of HIAB without a manifest is a run that has not ended.
    known = Enum.reject(known, &(&1.state == :instance and is_nil(&1.manifest_bytes)))

    (known ++ record(unknown, target, config))
    |> Enum.map(&Map.put_new(&1, :names, nil))
    |> Enum.sort_by(& &1.key)
  end

  # Those of the backups there are, and those that runs are writing.
  defp keys_in_use do
    recorded = BackupJob |> where([b], not is_nil(b.archive_key)) |> select([b], b.archive_key)
    writing = BackupJob |> where([b], not is_nil(b.unfinished)) |> select([b], b.unfinished)

    MapSet.new(Repo.all(recorded) ++ Enum.flat_map(Repo.all(writing), & &1["keys"]))
  end

  defp record([], _target, _config), do: []

  defp record(archives, target, config) do
    case Keys.current() do
      {:ok, key} -> record(archives, target, config, key)
      {:error, _no_key} -> Enum.map(archives, &Map.put(&1, :state, :other_key))
    end
  end

  defp record(archives, target, config, key) do
    deployments = Origin.deployments()

    read =
      Task.async_stream(archives, &StoredManifest.read(target, config, &1, key),
        max_concurrency: 8,
        timeout: :infinity
      )

    {archives, recorded} =
      archives
      |> Enum.zip_with(read, fn archive, {:ok, read} ->
        record_one(archive, read, target, deployments)
      end)
      |> Enum.unzip()

    recorded |> Enum.reject(&is_nil/1) |> Backups.announce_checked()
    archives
  end

  # The archive with its state, and the deployment it was recorded for.
  defp record_one(archive, {:error, :manifest_other_key}, _target, _deployments),
    do: {Map.put(archive, :state, :other_key), nil}

  defp record_one(archive, {:error, _reason}, _target, _deployments),
    do: {Map.put(archive, :state, :unreadable), nil}

  defp record_one(archive, {:ok, manifest}, target, deployments) do
    archive = Map.put(archive, :names, Origin.names(manifest))
    deployment_id = Origin.deployment_id(manifest, deployments)

    cond do
      is_nil(deployment_id) ->
        {Map.put(archive, :state, :unmatched), nil}

      inserted?(manifest, deployment_id, target) ->
        {Map.put(archive, :state, :recorded), deployment_id}

      true ->
        {Map.put(archive, :state, :not_recorded), nil}
    end
  end

  # One that the database does not take must not end the look for the others.
  defp inserted?(manifest, deployment_id, target) do
    insert(manifest, deployment_id, target)
    true
  rescue
    error ->
      Logger.error(
        "The backup #{manifest["key"]} could not be recorded: #{Exception.message(error)}"
      )

      false
  end

  # A backup can have completed since the records were read.
  defp insert(manifest, deployment_id, target) do
    unless MapSet.member?(keys_in_use(), manifest["key"]) do
      made_at = StoredManifest.made_at(manifest)

      %BackupJob{
        deployment_id: deployment_id,
        scheduled_at: made_at,
        trigger: if(manifest["trigger"] == "scheduled", do: :scheduled, else: :manual),
        prune_blocked: @found
      }
      |> BackupJob.archive_changeset(manifest, target.kind())
      |> Ecto.Changeset.change(completed_at: made_at)
      |> Repo.insert!()
    end
  end
end
