defmodule Homelab.Backups.TargetConfig do
  @moduledoc """
  Resolves the operator's chosen backup destination from Settings.

  Settings rather than a table because that is how every other driver here is
  configured — DNS tokens, registrar keys, the OIDC secret — and because one instance
  writes to one destination. Several destinations at once needs a `backup_targets`
  table, and this is deliberately the smaller thing.

  Nothing is guessed. An unconfigured or half-configured destination returns an error
  naming what is missing, so a backup refuses rather than writing somewhere nobody
  chose and nobody can find again.
  """

  alias Homelab.Backups.Targets.{LocalDisk, S3}
  alias Homelab.Infrastructure
  alias Homelab.Settings

  @kind_setting "backup_target_kind"
  @compression_setting "backup_compression"

  @doc """
  The configured target, or why there isn't one. `get` gives the value of a setting's key:
  a restore of HIAB itself has no Settings to read, and passes what the operator typed.
  """
  @spec resolve((String.t() -> String.t() | nil)) :: {:ok, module(), map()} | {:error, term()}
  def resolve(get \\ &Settings.get/1) do
    case get.(@kind_setting) do
      "local_disk" -> local_disk(get)
      "s3" -> s3(get)
      nil -> {:error, :no_target_configured}
      other -> {:error, {:unknown_target_kind, other}}
    end
  end

  @doc """
  The configured target, if what is written to it now is still there after HIAB's container
  is replaced. `resolve/0` is for reading what it already holds.
  """
  @spec resolve_for_writing() :: {:ok, module(), map()} | {:error, term()}
  def resolve_for_writing do
    case resolve() do
      {:ok, LocalDisk, %{root: root}} = resolved ->
        if Infrastructure.containerized?() and not LocalDisk.kept?(root),
          do: {:error, {:backup_root_not_mounted, root}},
          else: resolved

      other ->
        other
    end
  end

  @doc """
  Which place a resolved configuration writes to, without the credentials for it. Two that
  give the same place find each other's archives.
  """
  @spec place(map()) :: String.t()
  def place(%{root: root}), do: Path.expand(root)

  def place(%{endpoint: endpoint, bucket: bucket, prefix: prefix}),
    do: Enum.map_join([endpoint, bucket, prefix], "/", &String.trim(&1, "/"))

  @doc "True once a destination is configured well enough to attempt a backup."
  @spec configured?() :: boolean()
  def configured?, do: match?({:ok, _, _}, resolve())

  @doc "`:gzip` unless the operator turned it off for this instance."
  @spec compression() :: :gzip | :none
  def compression do
    case Settings.get(@compression_setting) do
      "none" -> :none
      _ -> :gzip
    end
  end

  @doc "The setting keys this module reads, so the UI and tests agree on their names."
  def settings_keys do
    %{
      kind: @kind_setting,
      compression: @compression_setting,
      root: "backup_root",
      s3: %{
        endpoint: "backup_s3_endpoint",
        bucket: "backup_s3_bucket",
        region: "backup_s3_region",
        prefix: "backup_s3_prefix",
        access_key_id: "backup_s3_access_key_id",
        secret_access_key: "backup_s3_secret_access_key",
        storage_class: "backup_s3_storage_class"
      }
    }
  end

  @doc "Which target module a stored kind refers to."
  def module_for("local_disk"), do: {:ok, LocalDisk}
  def module_for("s3"), do: {:ok, S3}
  def module_for(other), do: {:error, {:unknown_target_kind, other}}

  # -- kinds --

  defp local_disk(get) do
    case present(get.("backup_root")) do
      nil ->
        {:error, {:missing_settings, ["backup_root"]}}

      root ->
        if Path.type(root) == :absolute do
          {:ok, LocalDisk, %{root: root}}
        else
          {:error, {:relative_backup_root, root}}
        end
    end
  end

  defp s3(get) do
    keys = settings_keys().s3

    required = [:endpoint, :bucket, :access_key_id, :secret_access_key]
    values = Map.new(required, fn key -> {key, present(get.(keys[key]))} end)

    missing = Enum.filter(required, &is_nil(values[&1]))

    cond do
      missing != [] ->
        {:error, {:missing_settings, Enum.map(missing, &keys[&1])}}

      not web_address?(values.endpoint) ->
        {:error, {:endpoint_not_an_address, values.endpoint}}

      true ->
        {:ok, S3,
         values
         |> Map.put(:region, get.(keys.region) || "us-east-1")
         |> Map.put(:prefix, get.(keys.prefix) || "")
         |> Map.put(:storage_class, present(get.(keys.storage_class)))}
    end
  end

  defp web_address?(endpoint) do
    case URI.new(endpoint) do
      {:ok, %URI{scheme: scheme, host: host}} ->
        scheme in ["https", "http"] and host not in [nil, ""]

      {:error, _part} ->
        false
    end
  end

  defp present(nil), do: nil
  defp present(""), do: nil
  defp present(value) when is_binary(value), do: String.trim(value)
end
