defmodule Homelab.Backups.StoredManifest do
  @moduledoc """
  An archive's manifest, stored beside the archive as `<key>.manifest`.

  The manifest has the wrapped data key, and without it nothing opens the archive, recovery
  key or not. HIAB keeps it in its database, which is lost with the machine. So every
  archive has a copy where it is: an app's (`Homelab.Backups`) and HIAB's own
  (`Homelab.Backups.Instance`).

  It is written last, when the archive is whole, and removed first. It is JSON and not
  encrypted, so it says nothing that is secret: besides what `Homelab.Backups.Archive` puts
  in it, when it was made and by which HIAB, for an app which one it is and what it
  mounts, and for HIAB the id of its newest app.

  ## Who can write one

  Whoever can write to the destination can put a manifest there, and one says which app its
  archive is of and what a restore does with it. So HIAB signs its own, and takes nothing
  from another:

      HIAB manifest 1
      <fingerprint of the signing key>
      <HMAC-SHA256 of the JSON, under a key derived from the recovery key>
      <the JSON>

  The HMAC is over the JSON as it is stored, and is checked before the JSON is parsed. The
  JSON has the archive's key, so a manifest that was moved to another archive is refused.
  The fingerprint is not signed. It only tells a manifest from under another recovery key
  from one that was damaged, which is shown and changes nothing else.
  """

  alias Homelab.Backups.{Archive, Keys}

  @suffix ".manifest"
  @title "HIAB manifest 1"

  # One of HIAB's has about 300 bytes for each mount.
  @max_bytes 1024 * 1024

  # What Postgres takes for the columns that some of the numbers go in.
  @max_integer 2 ** 63 - 1

  @doc "The key of the manifest of the archive at `archive_key`."
  @spec key(String.t()) :: String.t()
  def key(archive_key), do: archive_key <> @suffix

  @doc "Whether `key` is a manifest's."
  @spec key?(String.t()) :: boolean()
  def key?(key), do: String.ends_with?(key, @suffix)

  @doc """
  The archives among `objects` at a destination, each with the size of its manifest there as
  `:manifest_bytes`, nil without one. The manifests are part of them, and are not in the
  list.
  """
  @spec archives([map()]) :: [map()]
  def archives(objects) do
    {manifests, archives} = Enum.split_with(objects, &key?(&1.key))
    sizes = Map.new(manifests, &{&1.key, &1.bytes})
    Enum.map(archives, &Map.put(&1, :manifest_bytes, sizes[key(&1.key)]))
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

  @doc "Stores `manifest` beside the archive it is of, signed for `recovery_key`."
  @spec write(module(), map(), map(), binary()) :: :ok | {:error, term()}
  def write(target, config, %{"key" => archive_key} = manifest, recovery_key) do
    signed = sign(manifest, recovery_key)

    if byte_size(signed) > @max_bytes,
      do: {:error, {:manifest_too_large, byte_size(signed)}},
      else: store(target, config, key(archive_key), signed)
  end

  @doc "How many bytes `write/4` stores for `manifest`, whatever the key."
  @spec size(map()) :: pos_integer()
  def size(manifest), do: manifest |> sign(<<0::256>>) |> byte_size()

  defp store(target, config, key, bytes) do
    case target.open(config, key, read_at_once: true) do
      {:ok, handle} ->
        with {:ok, handle} <- target.write(handle, bytes),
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

  defp sign(manifest, recovery_key) do
    key = Keys.manifest_key(recovery_key)
    json = Jason.encode!(manifest)
    Enum.join([@title, Keys.fingerprint_of(key), mac(key, json), json], "\n")
  end

  defp mac(key, json), do: :hmac |> :crypto.mac(:sha256, key, json) |> Base.encode16(case: :lower)

  @doc """
  Reads the manifest of `archive`, one of `archives/1`. One that is returned was signed for
  `recovery_key`, and has everything a list or a restore takes from it.

  `:manifest_other_key` is one that says it was signed for another.
  """
  @spec read(module(), map(), map(), binary()) :: {:ok, map()} | {:error, term()}
  def read(_target, _config, %{manifest_bytes: bytes}, _recovery_key)
      when is_integer(bytes) and bytes > @max_bytes,
      do: {:error, {:manifest_too_large, bytes}}

  def read(target, config, %{key: archive_key}, recovery_key) do
    case target.read_stream(config, key(archive_key), frame_size: @max_bytes) do
      {:ok, chunks} ->
        # It is written as one. More can have been put there since it was listed.
        bytes = chunks |> Enum.take(1) |> Enum.join()

        with {:ok, json} <- signed_json(bytes, Keys.manifest_key(recovery_key)),
             {:ok, manifest} <- decode(json),
             :ok <- same_key(manifest, archive_key),
             :ok <- made(manifest),
             :ok <- Archive.check_manifest(manifest),
             :ok <- usable(manifest),
             do: {:ok, manifest}

      {:error, reason} ->
        {:error, {:manifest_unreadable, inspect(reason)}}
    end
  rescue
    error -> {:error, {:manifest_unreadable, Exception.message(error)}}
  end

  defp signed_json(
         <<@title, "\n", fingerprint::binary-16, "\n", mac::binary-64, "\n", json::binary>>,
         key
       ) do
    cond do
      Plug.Crypto.secure_compare(mac, mac(key, json)) -> {:ok, json}
      fingerprint == Keys.fingerprint_of(key) -> not_signed()
      true -> {:error, :manifest_other_key}
    end
  end

  defp signed_json(_bytes, _key), do: not_signed()

  defp not_signed, do: {:error, {:manifest_damaged, "it is not as HIAB wrote it"}}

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

  # What it says is written to the database, and a mount's index into the scripts of a
  # restore (`Homelab.Backups.Restore`).
  defp usable(manifest) do
    odd = Enum.find(manifest, fn {field, value} -> not storable?([field, value]) end)

    cond do
      odd -> {:error, {:manifest_damaged, elem(odd, 0)}}
      not mounts?(manifest["mounts"]) -> {:error, {:manifest_damaged, "mounts"}}
      true -> :ok
    end
  end

  defp storable?(value) when is_binary(value), do: not String.contains?(value, <<0>>)
  defp storable?(value) when is_integer(value), do: abs(value) <= @max_integer
  defp storable?(value) when is_list(value), do: Enum.all?(value, &storable?/1)

  defp storable?(%{} = value),
    do: Enum.all?(value, fn {field, value} -> storable?(field) and storable?(value) end)

  defp storable?(_number_or_boolean_or_nil), do: true

  # HIAB's own archive has none.
  defp mounts?(nil), do: true

  defp mounts?(mounts) when is_list(mounts) do
    Enum.all?(mounts, &mount?/1) and Enum.uniq_by(mounts, & &1["index"]) == mounts
  end

  defp mounts?(_mounts), do: false

  defp mount?(%{"index" => index, "entries" => entries, "kind" => kind} = mount) do
    count?(index) and count?(entries) and kind in ["dir", "file"] and
      Enum.all?(~w(path type source), &is_binary(mount[&1]))
  end

  defp mount?(_mount), do: false

  defp count?(value), do: is_integer(value) and value >= 0

  @doc "When the backup of a manifest `read/4` returned was made."
  @spec made_at(map()) :: DateTime.t()
  def made_at(%{"created_at" => created_at}) do
    {:ok, at, 0} = DateTime.from_iso8601(created_at)
    at
  end
end
