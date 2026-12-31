defmodule Homelab.Backups.Destination do
  @moduledoc """
  The configured destination (`Homelab.Backups.TargetConfig`), once it is sure to be the
  place HIAB's backups are.

  A folder can be a disk or a share that is not mounted. What is there then is an empty
  folder of the same name, on the disk of the machine the backups are to survive. So HIAB
  puts a file in the folder (`Homelab.Backups.Targets.LocalDisk.mark/1`) and remembers in
  its settings that it did. A folder it has marked and that has no mark now is not the one.

  The mark is made when the folder is chosen in Settings, or at the first backup. A folder
  that was in use before there were marks gets one when the newest backups HIAB recorded are
  all in it. When one of them is not, it is not the one either, until the operator says it
  is (`accept/0`).
  """

  import Ecto.Query

  alias Homelab.Backups.{BackupJob, Instance, TargetConfig}
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.Infrastructure
  alias Homelab.Repo
  alias Homelab.Settings

  @marked "backup_destinations_marked"

  @type resolved :: {:ok, module(), map()} | {:error, term()}

  @doc """
  The destination, to read what it holds. `{:backup_disk_missing, root}` when the folder is
  not the one HIAB's backups are in.
  """
  @spec current() :: resolved()
  def current do
    with {:ok, target, config} <- TargetConfig.resolve(),
         :ok <- recognised(target, config),
         do: {:ok, target, config}
  end

  @doc """
  The destination, if what is written to it now is still there after HIAB's container is
  replaced. Writes nothing itself.
  """
  @spec for_writing() :: resolved()
  def for_writing do
    with {:ok, target, config} <- TargetConfig.resolve(),
         :ok <- mounted(target, config),
         :ok <- recognised(target, config),
         do: {:ok, target, config}
  end

  @doc "`for_writing/0` for a backup that is about to be written, which marks the folder."
  @spec claim() :: resolved()
  def claim do
    with {:ok, target, config} <- for_writing(),
         :ok <- mark(target, config),
         do: {:ok, target, config}
  end

  @doc """
  Marks a folder from before there were marks, which `current/0` gave because the newest
  backups HIAB recorded are in it. Archives HIAB has no record of do not make a folder the
  right one.
  """
  @spec mark_in_use(module(), map()) :: :ok | {:error, term()}
  def mark_in_use(LocalDisk, config) do
    if newest_unmarked() == [], do: :ok, else: mark(LocalDisk, config)
  end

  def mark_in_use(_target, _config), do: :ok

  @doc """
  Marks the configured folder as the one, whatever is in it or is not: the operator says so.
  """
  @spec accept() :: resolved()
  def accept do
    with {:ok, target, config} <- TargetConfig.resolve(),
         :ok <- mounted(target, config),
         :ok <- mark(target, config),
         do: {:ok, target, config}
  end

  @doc "`accept/0` for a destination that was just chosen, unless HIAB has marked it before."
  @spec accept_new() :: resolved()
  def accept_new do
    case TargetConfig.resolve() do
      {:ok, _target, config} ->
        if TargetConfig.place(config) in marked(), do: for_writing(), else: accept()

      error ->
        error
    end
  end

  # A folder that nothing is mounted at is part of the container.
  defp mounted(LocalDisk, %{root: root}) do
    if Infrastructure.containerized?() and not LocalDisk.kept?(root),
      do: {:error, {:backup_root_not_mounted, root}},
      else: :ok
  end

  defp mounted(_target, _config), do: :ok

  defp recognised(LocalDisk, %{root: root} = config) do
    missing = {:error, {:backup_disk_missing, root}}

    cond do
      LocalDisk.marked?(config) -> :ok
      TargetConfig.place(config) in marked() -> missing
      true -> if holds?(config, newest_unmarked()), do: :ok, else: missing
    end
  end

  defp recognised(_target, _config), do: :ok

  defp holds?(_config, []), do: true

  defp holds?(config, keys) do
    {:ok, archives} = LocalDisk.list(config, "")
    keys -- Enum.map(archives, & &1.key) == []
  end

  # What HIAB recorded in a folder before it marked one: the archives of the newest two
  # backups of each app and of HIAB. With only the newest, one night of backups into the
  # empty folder would make that the right one.
  defp newest_unmarked do
    if marked() == [], do: newest_of_apps() ++ newest_of_hiab(), else: []
  end

  defp newest_of_apps do
    newest_first =
      from b in in_folders(BackupJob),
        windows: [
          app: [partition_by: b.deployment_id, order_by: [desc: b.completed_at, desc: b.id]]
        ],
        select: %{key: b.archive_key, nth: over(row_number(), :app)}

    Repo.all(from b in subquery(newest_first), where: b.nth <= 2, select: b.key)
  end

  defp newest_of_hiab do
    Instance.Backup
    |> in_folders()
    |> order_by([b], desc: b.completed_at, desc: b.id)
    |> limit(2)
    |> select([b], b.archive_key)
    |> Repo.all()
  end

  defp in_folders(backups) do
    from b in backups,
      where: b.status == :completed and b.target_kind == ^LocalDisk.kind(),
      where: not is_nil(b.archive_key)
  end

  defp mark(LocalDisk, config) do
    case if(LocalDisk.marked?(config), do: :ok, else: put_mark(config)) do
      :ok -> remember(TargetConfig.place(config))
      {:error, reason} -> {:error, {:target_unavailable, reason}}
    end
  end

  defp mark(_target, _config), do: :ok

  # Another backup can have put it there since. A link or a folder of that name is no mark.
  defp put_mark(config) do
    with {:error, :eexist} = taken <- LocalDisk.mark(config),
         do: if(LocalDisk.marked?(config), do: :ok, else: taken)
  end

  defp marked do
    case Settings.get(@marked) do
      nil -> []
      places -> Jason.decode!(places)
    end
  end

  # One at a time, as each adds to the places it read.
  defp remember(place) do
    :global.trans({__MODULE__, self()}, fn -> add(place, marked()) end, [node()])
  end

  defp add(place, places) do
    if place not in places,
      do: {:ok, _} = Settings.set(@marked, Jason.encode!([place | places]), category: "backups")

    :ok
  end
end
