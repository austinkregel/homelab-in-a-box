defmodule Homelab.Backups.StoredManifest do
  @moduledoc """
  An archive's manifest, stored beside the archive as `<key>.manifest`.

  The manifest has the wrapped data key, and without it nothing opens the archive, recovery
  key or not. HIAB keeps it in its database, which is lost with the machine. So every
  archive has a copy where it is: an app's (`Homelab.Backups`) and HIAB's own
  (`Homelab.Backups.Instance`).

  It is written last, when the archive is whole, and removed first. It is JSON and not
  encrypted, so it says nothing that is secret: besides what `Homelab.Backups.Archive` puts
  in it, when it was made and by which HIAB, and for an app which one it is and what it
  mounts.
  """

  alias Homelab.Backups.Archive

  @suffix ".manifest"
  @frame_size 8 * 1024 * 1024

  @doc "The key of the manifest of the archive at `archive_key`."
  @spec key(String.t()) :: String.t()
  def key(archive_key), do: archive_key <> @suffix

  @doc "Whether `key` is a manifest's."
  @spec key?(String.t()) :: boolean()
  def key?(key), do: String.ends_with?(key, @suffix)

  @doc """
  The archives among `objects` at a destination, each with whether its manifest is there as
  `:manifest?`. The manifests are part of them, and are not in the list.
  """
  @spec archives([map()]) :: [map()]
  def archives(objects) do
    {manifests, archives} = Enum.split_with(objects, &key?(&1.key))
    there = MapSet.new(manifests, & &1.key)
    Enum.map(archives, &Map.put(&1, :manifest?, MapSet.member?(there, key(&1.key))))
  end

  @doc "What every manifest says besides what is in its archive: when it was made, and by what."
  @spec about(DateTime.t()) :: map()
  def about(%DateTime{} = made_at) do
    %{
      "created_at" => made_at |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "hiab_version" => to_string(Application.spec(:homelab, :vsn))
    }
  end

  @doc "The manifest to store: what `Homelab.Backups.Archive.create/5` returned, and `about`."
  @spec new(Archive.manifest(), map()) :: map()
  def new(archive, about),
    do: archive |> Map.new(fn {field, value} -> {to_string(field), value} end) |> Map.merge(about)

  @doc "Stores `manifest` beside the archive it is of."
  @spec write(module(), map(), map()) :: :ok | {:error, term()}
  def write(target, config, %{"key" => archive_key} = manifest) do
    case target.open(config, key(archive_key), read_at_once: true) do
      {:ok, handle} ->
        with {:ok, handle} <- target.write(handle, Jason.encode!(manifest)),
             {:ok, _stored} <- target.close(handle) do
          :ok
        else
          {:error, reason} ->
            target.abort(handle)
            {:error, {:target_write_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:target_unavailable, reason}}
    end
  end

  @doc """
  Reads the manifest of the archive at `archive_key`, and checks that it is whole: one that
  is returned has everything a list or a restore takes from it.
  """
  @spec read(module(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def read(target, config, archive_key) do
    case target.read_stream(config, key(archive_key), frame_size: @frame_size) do
      {:ok, chunks} ->
        with {:ok, manifest} <- chunks |> Enum.join() |> decode(),
             :ok <- same_key(manifest, archive_key),
             :ok <- made(manifest),
             :ok <- Archive.check_manifest(manifest),
             do: {:ok, manifest}

      {:error, reason} ->
        {:error, {:manifest_unreadable, inspect(reason)}}
    end
  rescue
    error -> {:error, {:manifest_unreadable, Exception.message(error)}}
  end

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, %{} = manifest} -> {:ok, manifest}
      _not_a_manifest -> {:error, {:manifest_damaged, "not JSON"}}
    end
  end

  # A manifest that was copied to another name opens nothing there.
  defp same_key(%{"key" => key}, key), do: :ok
  defp same_key(_manifest, _key), do: {:error, {:manifest_damaged, "key"}}

  defp made(manifest) do
    cond do
      not is_binary(manifest["hiab_version"]) -> {:error, {:manifest_damaged, "hiab_version"}}
      not time?(manifest["created_at"]) -> {:error, {:manifest_damaged, "created_at"}}
      true -> :ok
    end
  end

  defp time?(text),
    do: is_binary(text) and match?({:ok, _at, 0}, DateTime.from_iso8601(text))

  @doc "When the backup of a manifest `read/3` returned was made."
  @spec made_at(map()) :: DateTime.t()
  def made_at(%{"created_at" => created_at}) do
    {:ok, at, 0} = DateTime.from_iso8601(created_at)
    at
  end
end
