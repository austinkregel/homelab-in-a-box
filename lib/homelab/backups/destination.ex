defmodule Homelab.Backups.Destination do
  @moduledoc """
  The configured destination (`Homelab.Backups.TargetConfig`), once it is sure to be the
  place HIAB's backups are.

  A folder can be a disk or a share that is not mounted. What is there then is an empty
  folder of the same name, on the disk of the machine the backups are to survive. So HIAB
  puts a file in the folder (`Homelab.Backups.Targets.LocalDisk.mark/1`) and remembers in
  its settings that it did. A folder it has marked and that has no mark now is not the one.

  The mark is made when the folder is chosen in Settings, or at the first backup. A folder
  that was in use before there were marks gets one when there are archives in it. When there
  are none, and HIAB has recorded some there, it is not the one either.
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
  Marks a folder there are archives in, for one that was in use before there were marks.
  """
  @spec mark_in_use(module(), map()) :: :ok | {:error, term()}
  def mark_in_use(target, config), do: mark(target, config)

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
    cond do
      LocalDisk.marked?(config) -> :ok
      TargetConfig.place(config) in marked() -> {:error, {:backup_disk_missing, root}}
      not used?() -> :ok
      LocalDisk.list(config, "") == {:ok, []} -> {:error, {:backup_disk_missing, root}}
      true -> :ok
    end
  end

  defp recognised(_target, _config), do: :ok

  # Whether HIAB recorded a backup in a folder, before it marked one.
  defp used? do
    marked() == [] and
      Enum.any?([BackupJob, Instance.Backup], fn backups ->
        backups
        |> where([b], b.status == :completed and b.target_kind == ^LocalDisk.kind())
        |> where([b], not is_nil(b.archive_key))
        |> Repo.exists?()
      end)
  end

  defp mark(LocalDisk, config) do
    case if(LocalDisk.marked?(config), do: :ok, else: LocalDisk.mark(config)) do
      :ok -> remember(TargetConfig.place(config))
      {:error, reason} -> {:error, {:target_unavailable, reason}}
    end
  end

  defp mark(_target, _config), do: :ok

  defp marked do
    case Settings.get(@marked) do
      nil -> []
      places -> Jason.decode!(places)
    end
  end

  defp remember(place) do
    places = marked()

    if place not in places,
      do: {:ok, _} = Settings.set(@marked, Jason.encode!([place | places]), category: "backups")

    :ok
  end
end
