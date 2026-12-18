defmodule Homelab.Infrastructure.Registry do
  @moduledoc """
  Provisions the self-hosted Docker registry as two system containers:

    * `homelab-registry` — read-write, htpasswd-authenticated push target at
      `registry.<base_domain>`. Swarm nodes pull built/pushed images from here.
    * `homelab-registry-proxy` — a read-only pull-through cache of Docker Hub at
      `proxy-registry.<base_domain>`. Nodes opt in via a one-time `daemon.json`
      `registry-mirrors` entry.

  Both are fronted by the existing Traefik (via container labels) and covered by
  the wildcard `*.<base_domain>` cert. A registry in proxy mode cannot accept
  pushes, which is why the push target and the mirror are separate containers.
  """

  require Logger

  alias Homelab.Config
  alias Homelab.Docker.Client
  alias Homelab.Docker.ContainerReplace
  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.CertResolver
  alias Homelab.Infrastructure.Htpasswd

  @registry_name "homelab-registry"
  @proxy_name "homelab-registry-proxy"
  @auth_path "/auth"

  @doc "Delegates to `Homelab.Config.registry_configured?/0`."
  def configured?, do: Config.registry_configured?()

  @doc """
  Provisions (or re-provisions) the read-write registry: generates the htpasswd
  file from `credentials` (the stored ones by default), creates the container,
  uploads the auth file, starts it, wires Traefik, and best-effort creates the DNS
  record.

  The registry reads its htpasswd only from the file uploaded here, so new
  credentials take effect only through this.
  """
  @spec ensure_registry({String.t() | nil, String.t() | nil} | nil) ::
          {:ok, :started} | {:error, term()}
  def ensure_registry(credentials \\ Config.registry_credentials()) do
    case credentials do
      {username, password}
      when is_binary(username) and username != "" and is_binary(password) and password != "" ->
        with :ok <- Infrastructure.ensure_internal_network(),
             {:ok, htpasswd} <- Htpasswd.generate(username, password),
             :ok <- recreate_registry(htpasswd),
             :ok <- Infrastructure.connect_traefik_to_network(Infrastructure.internal_network()) do
          ensure_dns_record("registry.#{Config.base_domain()}")
          {:ok, :started}
        end

      _missing ->
        {:error, :missing_credentials}
    end
  end

  @doc """
  Provisions (or re-provisions) the pull-through Docker Hub mirror. A running mirror is
  replaced only once the image is pulled, and keeps running until the new one does.
  """
  def ensure_registry_proxy do
    with :ok <- Infrastructure.ensure_internal_network(),
         {:ok, _} <- pull_registry_image(),
         {:ok, _id} <-
           ContainerReplace.put(
             @proxy_name,
             {"homelab.system.role", "registry-mirror"},
             create_fun(@proxy_name, proxy_payload()),
             &start/1
           ),
         :ok <- Infrastructure.connect_traefik_to_network(Infrastructure.internal_network()) do
      ensure_dns_record("proxy-registry.#{Config.base_domain()}")
      {:ok, :started}
    end
  end

  @doc """
  The state of the read-write registry container, as Docker reports it: `:running`,
  `:stopped` (it exists but is not running), `:absent` (no such container), or
  `{:error, reason}` when Docker could not be asked.

  Read straight from the daemon rather than through the orchestrator: the registry is a
  plain container on every orchestrator, Swarm included, the same as Traefik.
  """
  @spec status() :: :running | :stopped | :absent | {:error, term()}
  def status do
    case Client.get("/containers/#{@registry_name}/json") do
      {:ok, %{"State" => %{"Running" => true}}} -> :running
      {:ok, %{"State" => %{"Running" => false}}} -> :stopped
      {:ok, body} -> {:error, {:unexpected_inspect_body, body}}
      {:error, {:not_found, _}} -> :absent
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Stops and removes the pull-through mirror container (its data volume is kept). A
  mirror that is already gone counts as removed.
  """
  @spec remove_proxy() :: :ok | {:error, term()}
  def remove_proxy, do: remove_container(@proxy_name)

  @doc """
  Stops and removes both registry containers (does not delete data volumes). Both
  removals are attempted; a container that is already gone counts as removed.

  Returns `{:error, {container_name, reason}}` for the first container that could not
  be removed.
  """
  @spec teardown() :: :ok | {:error, {String.t(), term()}}
  def teardown do
    [@registry_name, @proxy_name]
    |> Enum.map(fn name -> {name, remove_container(name)} end)
    |> Enum.find_value(:ok, fn
      {_name, :ok} -> nil
      {name, {:error, reason}} -> {:error, {name, reason}}
    end)
  end

  # --- internals ---

  defp remove_container(name) do
    case Client.delete("/containers/#{name}?force=true") do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Recreate the RW registry: pull → create (not started) → upload htpasswd → start. A
  # running registry is replaced only once the image is pulled, and keeps running until
  # the new one does.
  #
  # The auth file lands in the `homelab-registry-auth` volume, which the previous
  # registry mounts too: one that is put back because its replacement failed reads the
  # new credentials.
  defp recreate_registry(htpasswd) do
    tar = htpasswd_tar(htpasswd)

    upload_then_start = fn id ->
      with :ok <- Client.upload_archive(id, @auth_path, tar) do
        start(id)
      end
    end

    with {:ok, _} <- pull_registry_image(),
         {:ok, _id} <-
           ContainerReplace.put(
             @registry_name,
             {"homelab.system.role", "registry"},
             create_fun(@registry_name, registry_payload()),
             upload_then_start
           ) do
      :ok
    end
  end

  defp create_fun(name, payload), do: fn -> ContainerReplace.create_named(name, payload) end

  defp start(id), do: Client.post("/containers/#{id}/start")

  defp pull_registry_image do
    case Client.post_stream("/images/create?fromImage=registry:2") do
      :ok -> {:ok, :pulled}
      {:error, reason} -> {:error, {:pull_failed, reason}}
    end
  end

  defp registry_payload do
    %{
      "Image" => "registry:2",
      "Env" => [
        "REGISTRY_AUTH=htpasswd",
        "REGISTRY_AUTH_HTPASSWD_REALM=Registry Realm",
        "REGISTRY_AUTH_HTPASSWD_PATH=#{@auth_path}/htpasswd",
        "REGISTRY_STORAGE_DELETE_ENABLED=true"
      ],
      "Labels" => registry_labels("registry", "registry.#{Config.base_domain()}"),
      "HostConfig" => %{
        "NetworkMode" => Infrastructure.internal_network(),
        "RestartPolicy" => %{"Name" => "unless-stopped"},
        "Mounts" => [
          %{
            "Type" => "volume",
            "Source" => "homelab-registry-data",
            "Target" => "/var/lib/registry"
          },
          %{"Type" => "volume", "Source" => "homelab-registry-auth", "Target" => @auth_path}
        ]
      }
    }
  end

  defp proxy_payload do
    env =
      [
        "REGISTRY_PROXY_REMOTEURL=#{Homelab.Settings.get("registry_mirror_upstream", "https://registry-1.docker.io")}"
      ] ++ proxy_upstream_auth()

    %{
      "Image" => "registry:2",
      "Env" => env,
      "Labels" => registry_labels("registryproxy", "proxy-registry.#{Config.base_domain()}"),
      "HostConfig" => %{
        "NetworkMode" => Infrastructure.internal_network(),
        "RestartPolicy" => %{"Name" => "unless-stopped"},
        "Mounts" => [
          %{
            "Type" => "volume",
            "Source" => "homelab-registry-proxy-data",
            "Target" => "/var/lib/registry"
          }
        ]
      }
    }
  end

  defp proxy_upstream_auth do
    user = Homelab.Settings.get("registry_mirror_username")
    pass = Homelab.Settings.get("registry_mirror_password")

    if is_binary(user) and user != "" and is_binary(pass) and pass != "" do
      ["REGISTRY_PROXY_USERNAME=#{user}", "REGISTRY_PROXY_PASSWORD=#{pass}"]
    else
      []
    end
  end

  # Traefik Docker-provider routing labels. The wildcard cert covers the host, so
  # only the router rule/entrypoint/TLS + service port are needed. The router names the
  # ACME resolver only while ACME is ready (`CertResolver`), and the explicit
  # tls.domains then asks Traefik to obtain the wildcard up front.
  defp registry_labels(router, host) do
    base_domain = Config.base_domain()

    %{
      Infrastructure.system_label() => "true",
      "homelab.system.role" =>
        if(router == "registryproxy", do: "registry-mirror", else: "registry"),
      "traefik.enable" => "true",
      "traefik.http.routers.#{router}.rule" => "Host(`#{host}`)",
      "traefik.http.routers.#{router}.entrypoints" => "websecure",
      "traefik.http.routers.#{router}.tls" => "true",
      "traefik.http.routers.#{router}.tls.domains[0].main" => base_domain,
      "traefik.http.routers.#{router}.tls.domains[0].sans" => "*.#{base_domain}",
      "traefik.http.services.#{router}.loadbalancer.server.port" => "5000"
    }
    |> CertResolver.name_on_tls_routers()
  end

  # Uncompressed tar with a single `htpasswd` entry (the archive endpoint wants a
  # plain tar). Built via a temp file, mirroring the pattern in image_builder.ex.
  defp htpasswd_tar(htpasswd_line) do
    dir = Path.join(System.tmp_dir!(), "homelab-htpasswd-#{System.unique_integer([:positive])}")
    tar_path = dir <> ".tar"

    try do
      File.mkdir_p!(dir)
      file = Path.join(dir, "htpasswd")
      File.write!(file, htpasswd_line)
      :ok = :erl_tar.create(tar_path, [{~c"htpasswd", String.to_charlist(file)}], [])
      File.read!(tar_path)
    after
      File.rm_rf(dir)
      File.rm(tar_path)
    end
  end

  # Best-effort DNS A record for a registry hostname; the operator can also
  # manage records manually (e.g. a wildcard). Requires an operator-provided
  # `registry_host_ip` — skipped with a log otherwise.
  defp ensure_dns_record(fqdn) do
    case Homelab.Settings.get("registry_host_ip") do
      ip when is_binary(ip) and ip != "" ->
        Homelab.Networking.ensure_system_dns_record(fqdn, %{public_ip: ip})

      _ ->
        Logger.info(
          "Infrastructure.Registry: registry_host_ip unset; create the #{fqdn} A record manually"
        )

        {:ok, []}
    end
  end
end
