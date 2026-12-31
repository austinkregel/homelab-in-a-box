defmodule Homelab.Backups.Condition do
  @moduledoc """
  Whether the backups HIAB has recorded can be restored, by what is at the destination.

  An archive that is listed is not always one that can be restored. It can have been cut,
  what opens it (`Homelab.Backups.StoredManifest`) can be gone or damaged, and it can be from
  under another recovery key than the one in use. So the state of a backup
  (`archive_state` of its row) is

    * `:present` - all of it is there, and opens with the recovery key in use;
    * `:missing` - its archive is not there;
    * `:damaged` - its archive is not the size it was written with;
    * `:other_key` - it was made under another recovery key;
    * `:no_manifest` - its manifest is not there or is damaged, and could not be written
      again. HIAB can restore it, from the copy in its database, and nobody else can;
    * `:unchecked` - the destination did not say, and it was not missing or damaged when it
      last did.

  A manifest that is missing or wrong is written again from that copy. This is also how the
  backups get one that were made before there were any.

  Every size is compared, which a listing has. Of the manifests, only the newest of each app
  and of HIAB is read: that is the one a restore would take, and reading all of them every
  hour would be a request for each backup there is. So a manifest that was changed and kept
  its size is found once no newer backup is there, and an archive that was, once it is read.
  """

  import Ecto.Query

  alias Homelab.Backups.{BackupJob, Keys, Origin, StoredManifest, TargetConfig}
  alias Homelab.Repo
  alias Homelab.Services.ActivityLog

  @type state :: :present | :missing | :damaged | :other_key | :no_manifest | :unchecked

  @typedoc """
  What `states/5` and `unlisted/2` have to know of a completed backup: some fields of its
  row. `state` is what is known of it so far.
  """
  @type recorded :: %{
          schema: module(),
          id: integer(),
          deployment_id: integer() | nil,
          key: String.t(),
          kind: String.t(),
          place: String.t() | nil,
          completed_at: DateTime.t(),
          manifest: map(),
          state: state()
        }

  @doc """
  The state of each of `backups`, by `{schema, id}`. `archives` are what the destination
  listed (`StoredManifest.archives/1`), and `key` is the recovery key in use, or nil.

  Writes the manifests that are missing or wrong.
  """
  @spec states([recorded()], module(), map(), [map()], binary() | nil) :: %{tuple() => state()}
  def states(backups, target, config, archives, key) do
    there = Map.new(archives, &{&1.key, &1})
    place = {target.kind(), TargetConfig.place(config)}

    {whole, rest} =
      backups
      |> Enum.map(&{&1, archive_state(&1, listed(&1, place, there), key)})
      |> Enum.split_with(fn {_backup, state} -> state == :present end)

    whole
    |> Enum.map(&elem(&1, 0))
    |> manifest_states(target, config, there, key)
    |> Enum.concat(rest)
    |> Map.new(fn {backup, state} -> {id(backup), state} end)
  end

  @doc """
  The states of `backups` when the destination could not be listed. One that was missing or
  damaged still is: retention keeps older backups in its place, and would delete them if it
  counted again.
  """
  @spec unlisted([recorded()], binary() | nil) :: %{tuple() => state()}
  def unlisted(backups, key) do
    Map.new(backups, fn %{state: known} = backup ->
      cond do
        known in [:missing, :damaged] -> {id(backup), known}
        sealed_under?(backup, key) -> {id(backup), :unchecked}
        true -> {id(backup), :other_key}
      end
    end)
  end

  @doc "Whether an archive that is listed is of the size its manifest says."
  @spec whole?(map(), map()) :: boolean()
  def whole?(%{bytes: bytes}, manifest), do: bytes == manifest["stored_bytes"]

  defp id(%{schema: schema, id: id}), do: {schema, id}

  # Where a backup of an app was written is not recorded, and is nil.
  defp listed(%{kind: kind, place: at} = backup, {kind, place}, there) when at in [nil, place],
    do: there[backup.key]

  defp listed(_written_elsewhere, _place, _there), do: nil

  defp archive_state(_backup, nil, _key), do: :missing

  defp archive_state(backup, archive, key) do
    cond do
      not whole?(archive, backup.manifest) -> :damaged
      not sealed_under?(backup, key) -> :other_key
      true -> :present
    end
  end

  defp sealed_under?(_backup, nil), do: false

  defp sealed_under?(%{schema: schema, manifest: manifest}, key) do
    sealing_key =
      if schema == BackupJob, do: Keys.backup_master_key(key), else: Keys.bundle_key(key)

    Keys.fingerprint_of(sealing_key) == manifest["key_fingerprint"]
  end

  # -- their manifests --

  defp manifest_states([], _target, _config, _there, _key), do: []

  defp manifest_states(backups, target, config, there, key) do
    newest =
      backups
      |> Enum.group_by(&{&1.schema, &1.deployment_id})
      |> MapSet.new(fn {_of, backups} ->
        backups |> Enum.max_by(&{DateTime.to_unix(&1.completed_at), &1.id}) |> id()
      end)

    {right_size, wrong_size} =
      Enum.split_with(
        backups,
        &(there[&1.key].manifest_bytes == StoredManifest.size(&1.manifest))
      )

    {to_read, unread} = Enum.split_with(right_size, &(id(&1) in newest))

    # A task gets a copy of everything its function has, so that is not the whole listing.
    states =
      to_read
      |> Enum.map(&there[&1.key])
      |> Task.async_stream(&StoredManifest.read(target, config, &1, key),
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, read} -> read_state(read) end)

    {wrong, read} =
      to_read |> Enum.zip(states) |> Enum.split_with(fn {_backup, state} -> state == :wrong end)

    read ++
      Enum.map(unread, &{&1, :present}) ++
      write_again(wrong_size ++ Enum.map(wrong, &elem(&1, 0)), target, config, key)
  end

  defp read_state({:ok, _manifest}), do: :present
  # The destination listed it and does not give it.
  defp read_state({:error, {:manifest_unreadable, _reason}}), do: :unchecked
  defp read_state({:error, _wrong}), do: :wrong

  # A destination that refuses one is not asked for the others.
  defp write_again(backups, target, config, key) do
    {states, refused} =
      Enum.map_reduce(backups, :ok, fn
        backup, :ok ->
          case write(backup, target, config, key) do
            :ok -> {{backup, :present}, :ok}
            refused -> {{backup, :no_manifest}, refused}
          end

        backup, refused ->
          {{backup, :no_manifest}, refused}
      end)

    with {:error, reason} <- refused do
      count = Enum.count(states, fn {_backup, state} -> state == :no_manifest end)
      say_refused(count, reason)
    end

    states
  end

  defp write(%{schema: schema, id: id}, target, config, key) do
    case Repo.get(schema, id) do
      # Deleted since.
      nil ->
        :ok

      row ->
        manifest = complete(row)

        with :ok <- StoredManifest.write(target, config, manifest, key),
             do: keep(schema, id, manifest)
    end
  end

  defp keep(schema, id, manifest) do
    {_count, _} = schema |> where(id: ^id) |> Repo.update_all(set: [manifest: manifest])
    :ok
  end

  # What a manifest that was only in the database does not say.
  defp complete(%BackupJob{manifest: %{"created_at" => _} = manifest}), do: manifest

  defp complete(%BackupJob{} = job) do
    %{deployment: deployment} = Repo.preload(job, deployment: [:tenant, :app_template])
    Map.merge(job.manifest, Origin.about(job, deployment, job.completed_at))
  end

  defp complete(%{manifest: manifest}), do: manifest

  defp say_refused(count, reason) do
    ActivityLog.error(
      "backups",
      "Some backups cannot be restored without this HIAB: what opens them could not be " <>
        "stored beside them. HIAB tries again.",
      %{backups: count, reason: inspect(reason)}
    )
  end
end
