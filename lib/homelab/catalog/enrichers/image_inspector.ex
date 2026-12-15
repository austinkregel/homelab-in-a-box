defmodule Homelab.Catalog.Enrichers.ImageInspector do
  @moduledoc """
  Reads an image's config blob from its registry to extract metadata (ExposedPorts,
  Volumes, Env, Labels) without pulling the image.

  The registry conversation -- finding the registry, authenticating, fetching the
  manifest and blob -- is `Homelab.Registries.Distribution`'s, so this works against
  any registry that serves the Distribution API: Docker Hub, GHCR, lscr.io, Quay, ECR
  Public, GitLab's registry, and the self-hosted one.
  """

  require Logger

  alias Homelab.Registries.Distribution

  @single_image_manifests [
    "application/vnd.docker.distribution.manifest.v2+json",
    "application/vnd.oci.image.manifest.v1+json"
  ]

  @type enrichment_result :: %{
          ports: [map()],
          volumes: [map()],
          env: [map()],
          labels: map()
        }

  @spec inspect(String.t()) :: {:ok, enrichment_result()} | {:error, term()}
  def inspect(full_ref) when is_binary(full_ref) do
    Logger.info("[ImageInspector] Inspecting #{full_ref}")

    with {:ok, session} <- Distribution.connect(full_ref),
         {:ok, config_digest} <- config_digest(session),
         {:ok, config} <- Distribution.json_blob(session, config_digest) do
      result = extract_metadata(config)

      Logger.info(
        "[ImageInspector] #{full_ref}: #{length(result.env)} env, #{length(result.ports)} ports, #{length(result.volumes)} volumes"
      )

      {:ok, result}
    else
      {:error, reason} = err ->
        Logger.warning(
          "[ImageInspector] Failed to inspect #{full_ref}: #{Kernel.inspect(reason)}"
        )

        err
    end
  rescue
    e ->
      Logger.warning("[ImageInspector] Exception inspecting #{full_ref}: #{Exception.message(e)}")
      {:error, {:inspect_failed, Exception.message(e)}}
  end

  # A single-image manifest names its config blob directly; an index (multi-platform)
  # names one manifest per platform, and the metadata is read from linux/amd64's.
  defp config_digest(session) do
    case Distribution.manifest(session) do
      {:ok, %{"config" => %{"digest" => digest}}} ->
        {:ok, digest}

      {:ok, %{"manifests" => manifests}} when is_list(manifests) ->
        platform_config_digest(session, manifests)

      {:ok, other} ->
        {:error, {:unrecognised_manifest, Map.keys(other)}}

      {:error, _} = error ->
        error
    end
  end

  defp platform_config_digest(session, manifests) do
    case preferred_platform(manifests) do
      %{"digest" => digest} ->
        case Distribution.manifest(session, digest, @single_image_manifests) do
          {:ok, %{"config" => %{"digest" => config_digest}}} -> {:ok, config_digest}
          {:ok, other} -> {:error, {:unrecognised_manifest, Map.keys(other)}}
          {:error, _} = error -> error
        end

      nil ->
        {:error, :no_manifests_found}
    end
  end

  defp preferred_platform(manifests) do
    Enum.find(manifests, &(platform(&1) == {"linux", "amd64"})) ||
      Enum.find(manifests, &match?({"linux", _}, platform(&1))) ||
      List.first(manifests)
  end

  defp platform(manifest) do
    platform = manifest["platform"] || %{}
    {platform["os"], platform["architecture"]}
  end

  @doc false
  def extract_metadata(config) do
    container_config = config["config"] || config["container_config"] || %{}

    ports = parse_exposed_ports(container_config["ExposedPorts"])
    volumes = parse_volumes(container_config["Volumes"])
    env = parse_env(container_config["Env"])
    labels = container_config["Labels"] || %{}

    %{ports: ports, volumes: volumes, env: env, labels: labels}
  end

  @doc false
  def parse_exposed_ports(nil), do: []

  # ExposedPorts keys are `"<port>/<proto>"`, and the proto half is kept rather than
  # split off and dropped. An image declaring `EXPOSE 27900/udp` previously enriched to
  # a TCP port map — the number looked right in the UI, so the loss was invisible until
  # the deployed container turned out to be unreachable.
  @doc false
  def parse_exposed_ports(ports) when is_map(ports) do
    Enum.map(ports, fn {port_spec, _} ->
      {port_num, protocol} =
        case String.split(port_spec, "/", parts: 2) do
          [num, "udp"] -> {num, "udp"}
          [num | _] -> {num, "tcp"}
        end

      %{
        "internal" => port_num,
        "external" => port_num,
        "description" => nil,
        "optional" => false,
        "protocol" => protocol,
        "role" => Homelab.Catalog.Enrichers.PortRoles.infer(port_num)
      }
    end)
  end

  @doc false
  def parse_volumes(nil), do: []

  @doc false
  def parse_volumes(volumes) when is_map(volumes) do
    Enum.map(volumes, fn {path, _} ->
      %{
        "path" => path,
        "description" => nil,
        "optional" => false
      }
    end)
  end

  @doc false
  def parse_env(nil), do: []

  @doc false
  def parse_env(env_list) when is_list(env_list) do
    env_list
    |> Enum.map(fn env_str ->
      case String.split(env_str, "=", parts: 2) do
        [key, value] -> {key, value}
        [key] -> {key, ""}
      end
    end)
    |> Enum.reject(fn {key, _} -> system_env?(key) end)
    |> Enum.map(fn {key, value} -> %{"key" => key, "value" => value} end)
  end

  @system_env_prefixes ~w(PATH HOME HOSTNAME LANG LC_ TERM SHLVL _ GOPATH JAVA_HOME
                          S6_ PS1 VIRTUAL_ENV PHP_INI LSIO_ GPG_KEY PYTHON
                          NVIDIA_ DOTNET_ ASPNET NODE_VERSION YARN_VERSION
                          PHPIZE_DEPS PHP_CFLAGS PHP_VERSION)

  @system_env_exact ~w(MEMORY_LIMIT LSIO_FIRST_PARTY)

  @doc false
  def system_env?(key) do
    key in @system_env_exact or
      Enum.any?(@system_env_prefixes, fn prefix -> String.starts_with?(key, prefix) end)
  end
end
