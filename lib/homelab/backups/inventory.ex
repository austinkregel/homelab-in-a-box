defmodule Homelab.Backups.Inventory do
  @moduledoc """
  Compares what HIAB has recorded about its backups with what is at the destination.

  A record says that an archive was written, and not that it is still there: the disk can
  be another one, the destination can have been changed, and somebody can have deleted it.
  And an archive can be there without a record: a HIAB that was restored from its own backup
  knows nothing of what was backed up after it.

  `look/0` lists the destination once and

    * notes on every completed backup whether it could be restored from what is there, and
      writes the manifests that are missing or wrong (`Homelab.Backups.Condition`);
    * records the archives that have a manifest and no record, each under the app it is of
      (`Homelab.Backups.Origin`). Retention never deletes those: HIAB cannot tell whether
      another one still uses them.

  It runs when HIAB starts and every hour (`Homelab.Services.BackupScheduler`), and when a
  page that shows backups is opened. When the destination cannot be listed, whether the
  archives are there is not known, and is noted as that.
  """

  import Ecto.Query

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.Condition
  alias Homelab.Backups.Destination
  alias Homelab.Backups.ForgottenArchive
  alias Homelab.Backups.Instance
  alias Homelab.Backups.Keys
  alias Homelab.Backups.Looks
  alias Homelab.Backups.Origin
  alias Homelab.Backups.StoredManifest
  alias Homelab.Repo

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
  def look, do: Looks.next()

  @doc "What `look/0` does, for `Homelab.Backups.Looks`, which runs it."
  @spec compare() :: {:ok, [map()]} | {:error, term()}
  def compare do
    # Read first: a backup that completes while the listing is read is not in either.
    recorded = recorded()
    key = recovery_key()

    case list() do
      {:ok, target, config, archives} ->
        mark_in_use(target, config)
        note(recorded, Condition.states(recorded, target, config, archives, key))
        {:ok, classify(archives, target, config, key)}

      {:error, reason} ->
        note(recorded, Condition.unlisted(recorded, key))
        {:error, reason}
    end
  end

  @doc "Notes that whether the archives are there is not known."
  @spec unlisted() :: :ok
  def unlisted do
    recorded = recorded()
    note(recorded, Condition.unlisted(recorded, recovery_key()))
  end

  # nil without one. Nothing at the destination opens then.
  defp recovery_key do
    case Keys.current() do
      {:ok, key} -> key
      {:error, _reason} -> nil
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
    for schema <- [BackupJob, Instance.Backup],
        backup <-
          schema
          |> where([b], b.status == :completed and not is_nil(b.archive_key))
          |> Repo.all() do
      %{
        schema: schema,
        id: backup.id,
        deployment_id: Map.get(backup, :deployment_id),
        key: backup.archive_key,
        kind: backup.target_kind,
        place: Map.get(backup, :destination),
        completed_at: backup.completed_at,
        manifest: backup.manifest || %{},
        state: backup.archive_state
      }
    end
  end

  defp note(recorded, states) do
    changed =
      for backup <- recorded,
          state = states[{backup.schema, backup.id}],
          state != backup.state,
          do: {{backup.schema, state}, backup}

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

  # -- the archives --

  defp classify(archives, target, config, key) do
    recorded = keys_in_use()
    forgotten = ForgottenArchive |> select([f], f.archive_key) |> Repo.all() |> MapSet.new()

    own =
      Instance.Backup
      |> where(status: :completed)
      |> select([b], b.archive_key)
      |> Repo.all()
      |> MapSet.new()

    {known, unknown} =
      archives
      # An archive of HIAB with neither is a run that has not ended.
      |> Enum.reject(
        &(Instance.object?(&1.key) and is_nil(&1.manifest_bytes) and &1.key not in own)
      )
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

    (known ++ record(unknown, target, config, key))
    |> Enum.map(&Map.put_new(&1, :names, nil))
    |> Enum.sort_by(& &1.key)
  end

  # Those of the backups there are, and those that runs are writing.
  defp keys_in_use do
    recorded = BackupJob |> where([b], not is_nil(b.archive_key)) |> select([b], b.archive_key)
    writing = BackupJob |> where([b], not is_nil(b.unfinished)) |> select([b], b.unfinished)

    MapSet.new(Repo.all(recorded) ++ Enum.flat_map(Repo.all(writing), & &1["keys"]))
  end

  defp record([], _target, _config, _key), do: []

  defp record(archives, _target, _config, nil),
    do: Enum.map(archives, &Map.put(&1, :state, :other_key))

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

      inserted?(archive, manifest, deployment_id, target) ->
        {Map.put(archive, :state, :recorded), deployment_id}

      true ->
        {Map.put(archive, :state, :not_recorded), nil}
    end
  end

  # One that the database does not take must not end the look for the others.
  defp inserted?(archive, manifest, deployment_id, target) do
    insert(archive, manifest, deployment_id, target)
    true
  rescue
    error ->
      Logger.error("The backup #{archive.key} could not be recorded: #{Exception.message(error)}")
      false
  end

  # A backup can have completed since the records were read.
  defp insert(archive, manifest, deployment_id, target) do
    unless MapSet.member?(keys_in_use(), archive.key) do
      made_at = StoredManifest.made_at(manifest)

      %BackupJob{
        deployment_id: deployment_id,
        scheduled_at: made_at,
        trigger: if(manifest["trigger"] == "scheduled", do: :scheduled, else: :manual),
        prune_blocked: @found
      }
      |> BackupJob.archive_changeset(manifest, target.kind())
      |> Ecto.Changeset.change(
        completed_at: made_at,
        archive_state: if(Condition.whole?(archive, manifest), do: :present, else: :damaged)
      )
      |> Repo.insert!()
    end
  end
end
