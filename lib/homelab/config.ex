defmodule Homelab.Config do
  @moduledoc """
  Centralized access to pluggable driver modules and platform settings.

  Each driver category has a configured list of available modules. Drivers
  describe themselves via `driver_id/0`, `display_name/0`, and `description/0`
  callbacks, so no hardcoded maps are needed.

  The active driver for single-choice categories (orchestrator, gateway, etc.)
  is stored in `Homelab.Settings` and resolved by `driver_id` at runtime.
  Application env overrides take precedence (useful for tests via Mox).
  """

  alias Homelab.Docker.Network

  # -- Single-choice drivers (one active at a time) --

  @orchestrators [
    Homelab.Orchestrators.DockerEngine,
    Homelab.Orchestrators.DockerSwarm
  ]

  @gateways [
    Homelab.Gateways.Traefik
  ]

  @identity_brokers [
    Homelab.IdentityBrokers.GenericOidc
  ]

  @registrars [
    Homelab.Registrars.Cloudflare,
    Homelab.Registrars.Namecheap
  ]

  @dns_providers [
    Homelab.DnsProviders.Cloudflare,
    Homelab.DnsProviders.Unifi,
    Homelab.DnsProviders.Pihole
  ]

  @doc """
  The active orchestrator: an application-env override (tests), else the one recorded in
  Settings, else, with none recorded, the one the daemon runs.

  Never `nil` — every deploy path depends on it, so a host with no recorded selection
  yet (first boot, before `Bootstrap.backfill_orchestrator/0` runs) resolves to what
  the daemon actually is rather than to a constant. Guessing "Docker Engine" on a
  Swarm host would treat its running services as absent.

  Raises when the recorded id names no driver, or when nothing is recorded and the
  daemon cannot be asked: there is no answer to act on. `fetch_orchestrator/0` returns
  those as errors instead.
  """
  def orchestrator do
    case fetch_orchestrator() do
      {:ok, module} ->
        module

      {:error, {:unknown_orchestrator, id, valid}} ->
        raise """
        The recorded orchestrator #{inspect(id)} names no driver; the orchestrators are \
        #{Enum.join(valid, ", ")}. Choose one in Settings › Infrastructure.
        """

      {:error, reason} ->
        raise """
        No orchestrator is recorded, and #{describe_orchestrator_error(reason)}. \
        Check that the daemon is reachable.
        """
    end
  end

  @doc """
  The orchestrator in effect, as `orchestrator/0` resolves it. `{:error, {:unknown_orchestrator,
  id, valid_ids}}` when the recorded id names no driver, and `{:error, reason}` when nothing
  is recorded and the daemon cannot be asked.
  """
  @spec fetch_orchestrator() :: {:ok, module()} | {:error, term()}
  def fetch_orchestrator do
    case Application.get_env(:homelab, :orchestrator) do
      nil -> recorded_orchestrator()
      module -> {:ok, module}
    end
  end

  defp recorded_orchestrator do
    case Homelab.Settings.get("orchestrator") do
      id when id in [nil, ""] -> inferred_orchestrator()
      id -> orchestrator_by_id(id)
    end
  end

  @doc """
  The orchestrator driver whose `driver_id/0` is `id`, or
  `{:error, {:unknown_orchestrator, id, valid_ids}}`, where `valid_ids` are the ids the
  drivers give themselves.
  """
  @spec orchestrator_by_id(term()) ::
          {:ok, module()} | {:error, {:unknown_orchestrator, term(), [String.t()]}}
  def orchestrator_by_id(id) do
    modules = orchestrators()

    case driver_by_id(modules, id) do
      nil -> {:error, {:unknown_orchestrator, id, Enum.map(modules, & &1.driver_id())}}
      module -> {:ok, module}
    end
  end

  @doc """
  Records the orchestrator `id` names. An id that names no driver is refused with
  `orchestrator_by_id/1`'s error and nothing is recorded; a write the database refuses
  is `{:error, changeset}`.
  """
  @spec put_orchestrator(term()) ::
          {:ok, module()}
          | {:error, {:unknown_orchestrator, term(), [String.t()]} | Ecto.Changeset.t()}
  def put_orchestrator(id) do
    with {:ok, module} <- orchestrator_by_id(id),
         {:ok, _setting} <- Homelab.Settings.set("orchestrator", module.driver_id()) do
      {:ok, module}
    end
  end

  @doc "What went wrong resolving or recording an orchestrator, as a sentence for the operator."
  @spec describe_orchestrator_error(term()) :: String.t()
  def describe_orchestrator_error({:unknown_orchestrator, id, valid}),
    do: "#{inspect(id)} names no orchestrator; the orchestrators are #{Enum.join(valid, ", ")}."

  def describe_orchestrator_error(%Ecto.Changeset{} = changeset),
    do: Homelab.ChangesetErrors.to_sentence(changeset)

  def describe_orchestrator_error(reason),
    do: "asking the Docker daemon whether this host is a Swarm manager failed: #{inspect(reason)}"

  def gateway, do: active_driver(:gateway, @gateways)
  def identity_broker, do: active_driver(:identity_broker, @identity_brokers)
  def registrar, do: active_driver(:registrar, @registrars)
  def public_dns_provider, do: active_driver(:public_dns_provider, @dns_providers)
  def internal_dns_provider, do: active_driver(:internal_dns_provider, @dns_providers)

  def orchestrators, do: available_drivers(:orchestrators, @orchestrators)
  def gateways, do: available_drivers(:gateways, @gateways)
  def identity_brokers, do: available_drivers(:identity_brokers, @identity_brokers)
  def registrars, do: available_drivers(:registrars, @registrars)
  def dns_providers, do: available_drivers(:dns_providers, @dns_providers)

  # -- Multi-choice drivers (all enabled simultaneously) --

  @registries [
    Homelab.Registries.DockerHub,
    Homelab.Registries.GHCR,
    Homelab.Registries.ECR
  ]

  # Every available catalog source. None is a "wall of apps" by default — the
  # user opts in per source from Settings → Catalog. `os_bases` (base OS images
  # for the Workbench) is enabled by default; the four community catalogs are
  # opt-in but never removed.
  @application_catalogs [
    Homelab.Catalogs.OsBases,
    Homelab.Catalogs.Curated,
    Homelab.Catalogs.LinuxServer,
    Homelab.Catalogs.Hotio,
    Homelab.Catalogs.AwesomeSelfhosted
  ]

  @default_enabled_catalogs ["os_bases"]

  def registries, do: available_drivers(:registries, @registries)

  @doc "Every catalog source module, regardless of enabled state (for the settings UI)."
  def all_application_catalogs,
    do: Application.get_env(:homelab, :application_catalogs, @application_catalogs)

  @doc """
  The currently-enabled catalog source modules. An `:application_catalogs` app-env
  override (used by tests) wins; otherwise the enabled set comes from the
  `enabled_catalogs` setting (a JSON list of driver_ids), defaulting to os_bases.
  """
  def application_catalogs do
    case Application.get_env(:homelab, :application_catalogs) do
      nil ->
        enabled = enabled_catalog_ids()
        Enum.filter(@application_catalogs, &(&1.driver_id() in enabled))

      override ->
        override
    end
  end

  defp enabled_catalog_ids do
    case Homelab.Settings.get("enabled_catalogs") do
      nil ->
        @default_enabled_catalogs

      json when is_binary(json) ->
        case Jason.decode(json) do
          {:ok, ids} when is_list(ids) -> ids
          _ -> @default_enabled_catalogs
        end
    end
  end

  # -- Registry availability for image refs --

  @doc """
  Determines the registry driver_id for a given image reference.
  Used to check if the registry hosting an image is available.
  """
  def registry_for_image(nil), do: "dockerhub"
  def registry_for_image(""), do: "dockerhub"

  def registry_for_image(full_ref) do
    cond do
      String.starts_with?(full_ref, registry_ref_prefix() <> "/") -> "self_hosted"
      String.starts_with?(full_ref, "ghcr.io/") -> "ghcr"
      String.starts_with?(full_ref, "public.ecr.aws/") -> "ecr"
      String.starts_with?(full_ref, "lscr.io/") -> "dockerhub"
      String.starts_with?(full_ref, "docker.io/") -> "dockerhub"
      true -> "dockerhub"
    end
  end

  @doc """
  Returns true if the registry for a given image ref is available
  (either always-public or explicitly configured with credentials).
  """
  def image_pullable?(full_ref) do
    registry_id = registry_for_image(full_ref)

    if registry_id == "self_hosted" do
      registry_configured?()
    else
      pullable_external?(registry_id)
    end
  end

  defp pullable_external?(registry_id) do
    case Enum.find(registries(), fn mod ->
           function_exported?(mod, :driver_id, 0) and mod.driver_id() == registry_id
         end) do
      nil ->
        registry_id == "dockerhub"

      mod ->
        if function_exported?(mod, :configured?, 0) do
          mod.configured?()
        else
          true
        end
    end
  end

  @doc """
  Returns a list of registry driver_ids that are currently available for pulling.
  """
  def available_registry_ids do
    always_available = ["dockerhub"]

    configured =
      registries()
      |> Enum.filter(fn mod ->
        Code.ensure_loaded?(mod) and
          if(function_exported?(mod, :configured?, 0), do: mod.configured?(), else: true)
      end)
      |> Enum.map(fn mod -> mod.driver_id() end)

    Enum.uniq(always_available ++ configured)
  end

  # -- Other settings --

  @base_domain_unconfigured_message """
  No base domain is configured, so there is nothing to put this app's routes, the
  registry and the wildcard certificate under.

  Set HOMELAB_BASE_DOMAIN on the container to the public base domain, for example:

      HOMELAB_BASE_DOMAIN=homelab.example.com

  With docker-compose.prod.yml, put that line in the .env file next to it. With
  build_from_scratch.sh, export it before running the script. Once a base domain is
  saved in Settings › General (the setup wizard saves one), the saved one is used.
  """

  @doc """
  The domain every deployment, the registry and the app's own route live under, or
  `{:error, :base_domain_unconfigured}` when there is none.

  Resolution order, the same as `AdoptionPolicy.fetch_adoption_root/0`:

    1. the `:base_domain` app env, a test-only override that nothing sets outside tests;
    2. the operator's `base_domain` Setting, from the setup wizard or Settings › General;
    3. `HOMELAB_BASE_DOMAIN`, via the `:env_base_domain` app env (runtime.exs).

  There is no default: `Homelab.BaseDomainCheck` refuses to start the app without one.

  Read through `get_cached/2`, like `wildcard_domains/0` and `forward_auth_address/0`:
  `HomelabWeb.Plugs.HoldingPage` calls this on every request and `SpecBuilder` on paths
  with no database checked out. `Settings.set/3` and `delete/1` keep the cache current.
  """
  @spec fetch_base_domain() :: {:ok, String.t()} | {:error, :base_domain_unconfigured}
  def fetch_base_domain do
    configured =
      Application.get_env(:homelab, :base_domain) ||
        Homelab.Settings.get_cached("base_domain") ||
        Application.get_env(:homelab, :env_base_domain)

    case configured do
      domain when is_binary(domain) -> {:ok, domain}
      nil -> {:error, :base_domain_unconfigured}
    end
  end

  @doc """
  The base domain; see `fetch_base_domain/0`. Raises, saying how to set one, when none
  is configured.
  """
  @spec base_domain() :: String.t()
  def base_domain do
    case fetch_base_domain() do
      {:ok, domain} ->
        domain

      {:error, :base_domain_unconfigured} ->
        raise ArgumentError, @base_domain_unconfigured_message
    end
  end

  @doc "How to configure a base domain, for an operator who has none."
  def base_domain_unconfigured_message, do: @base_domain_unconfigured_message

  @doc """
  The parent domains a wildcard certificate is held for, most specific first.

  `base_domain` is always in the list: `Infrastructure.self_ingress_yaml/2` provisions
  `*.<base_domain>` unconditionally, so that wildcard exists whether or not anyone
  configured it, and a router under it should reuse it rather than order its own cert.

  Additional parents come from the `wildcard_domains` Setting. They are not free —
  Traefik will attempt a DNS-01 challenge for each one a route actually matches, which
  needs the plane's DNS token to have authority over that zone. Listing a parent is the
  operator asserting it does.

  Sorted longest-first so the list reads most-specific-first for a human. Callers do not
  depend on the order: coverage is an exact one-label test, so at most one parent can
  match any given host.

  Read through `get_cached/2` rather than `get/1`. `SpecBuilder` builds labels on paths
  with no database checked out — the same trap that took 38 specs down when
  `forward_auth_address/0` first read straight through.
  """
  def wildcard_domains do
    configured =
      "wildcard_domains"
      |> Homelab.Settings.get_cached("")
      |> to_string()
      |> String.split([",", "\n"], trim: true)
      |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("*.")))
      |> Enum.reject(&(&1 == ""))

    [base_domain() | configured]
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  @doc "The one of `wildcard_domains/0` whose wildcard certificate `host` is served with, or nil."
  @spec wildcard_domain_of(term()) :: String.t() | nil
  def wildcard_domain_of(host), do: Enum.find(wildcard_domains(), &under_wildcard?(host, &1))

  @doc "Whether the wildcard certificate of `parent` covers `host`."
  @spec under_wildcard?(term(), term()) :: boolean()
  def under_wildcard?(parent, parent) when is_binary(parent) and parent != "" do
    # The APEX is not one-label-under itself, but it IS the `main` name on the plane's
    # wildcard cert (`self_ingress_yaml/2` asks for `main: <base_domain>` + `*.<base>`).
    # An apex router (Synapse's `example.com/.well-known/matrix/*`) must reuse that cert,
    # not order a fresh single-name one. Because `wildcard_domains/0` is sorted
    # longest-first, this exact match is found before any shorter suffix, so the invariant
    # that at most one parent matches a host still holds.
    true
  end

  def under_wildcard?(host, parent)
      when is_binary(host) and is_binary(parent) and parent != "" do
    # Splitting on the FIRST dot is what enforces the single-label rule structurally:
    # the head is a label that cannot itself contain a dot, so `a.b.lab.example.com`
    # yields `"a"` + `"b.lab.example.com"` and simply fails to match the parent.
    case String.split(host, ".", parts: 2) do
      [label, ^parent] -> label != ""
      _ -> false
    end
  end

  def under_wildcard?(_host, _parent), do: false

  # The address Traefik's forwardAuth middleware calls to authorize a request on a
  # `:sso_protected` route. Authentik's outpost shape, because that is what this
  # default has always been.
  @default_forward_auth_address "http://authentik-proxy:9000/outpost.goauthentik.io/auth/nginx"

  @doc """
  The forward-auth endpoint for `:sso_protected` routes.

  This was hardcoded in `SpecBuilder.exposure_middleware_labels/2`, naming a host,
  `authentik-proxy`, that this application never provisions and gave the operator no way
  to change. Deployed workloads are named `homelab_<tenant>_<app>`, so nothing deployed
  here could ever answer to it.

  Making it a Setting does not make SSO work; it makes it *possible* to point at
  something that does. Traefik fails closed on an unreachable forwardAuth backend
  (500, not open), so a wrong or unset value is an availability problem, not an
  exposure one.

  The default is the historical hardcoded value, so behaviour is unchanged until an
  operator sets the `forward_auth_address` Setting.

  Reads through `get_cached/2`, not `get/2`: `SpecBuilder.build/1` runs on every deploy
  and is exercised by no-DB unit tests, so a Repo call here turns a pure label-building
  function into one that needs a sandbox connection. `Settings.set/3` and `delete/1`
  both maintain the ETS entry, so the cached read is authoritative.
  """
  def forward_auth_address do
    case Homelab.Settings.get_cached("forward_auth_address") do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> @default_forward_auth_address
          trimmed -> trimmed
        end

      _ ->
        @default_forward_auth_address
    end
  end

  @doc "The default forward-auth endpoint, shown as the placeholder in Settings."
  def default_forward_auth_address, do: @default_forward_auth_address

  # -- Self-hosted registry --

  @doc """
  The hostname prefix for images stored in the self-hosted registry, e.g.
  `"registry.example.com"`. Deploy specs reference images under this prefix.
  """
  def registry_ref_prefix, do: "registry.#{base_domain()}"

  @doc "The hostname of the pull-through Docker Hub mirror."
  def registry_mirror_host, do: "proxy-registry.#{base_domain()}"

  @doc """
  Whether the self-hosted registry is enabled and has push/pull credentials.

  An `:registry_enabled` application-env override takes precedence (test seam).
  """
  def registry_configured? do
    enabled? =
      case Application.get_env(:homelab, :registry_enabled) do
        nil -> Homelab.Settings.get("registry_enabled") == "true"
        override -> override == true or override == "true"
      end

    enabled? and match?({u, p} when is_binary(u) and is_binary(p), registry_credentials())
  end

  @doc """
  The registry push/pull credentials as `{username, password}`, or `nil` when
  either is unset. An `:registry_credentials` application-env override takes
  precedence (test seam).
  """
  def registry_credentials do
    case Application.get_env(:homelab, :registry_credentials) do
      {u, p} when is_binary(u) and is_binary(p) ->
        {u, p}

      _ ->
        username = Homelab.Settings.get("registry_username")
        password = Homelab.Settings.get("registry_password")

        if is_binary(username) and username != "" and is_binary(password) and password != "" do
          {username, password}
        else
          nil
        end
    end
  end

  def tenant_setting(tenant, key, default \\ nil) do
    Map.get(tenant.settings || %{}, key, platform_default(key, default))
  end

  # -- Driver resolution --

  defp active_driver(category, defaults) do
    case Application.get_env(:homelab, category) do
      nil ->
        modules = available_drivers(category, defaults)
        setting_key = Atom.to_string(category)

        case Homelab.Settings.get(setting_key) do
          nil -> nil
          selected_id -> driver_by_id(modules, selected_id)
        end

      module ->
        module
    end
  end

  # `Code.ensure_loaded?/1` first: in a release, modules load lazily, and
  # `function_exported?/3` reports FALSE for a module that simply has not been loaded
  # yet. Without this, a driver the operator selected in Settings can fail to resolve —
  # the selection looks ignored.
  defp driver_by_id(modules, id) do
    Enum.find(modules, fn mod ->
      Code.ensure_loaded?(mod) and function_exported?(mod, :driver_id, 0) and
        mod.driver_id() == id
    end)
  end

  # `category` is the plural key for a driver catalogue (a list), but `active_driver/2`
  # also passes the SINGULAR key, which may hold a single module override — or an
  # explicit nil. Only a real list overrides the defaults; anything else leaves the
  # catalogue intact, so we never hand `Enum.find/2` a module or a nil.
  defp available_drivers(category, defaults) do
    case Application.get_env(:homelab, category) do
      list when is_list(list) -> list
      _ -> defaults
    end
  end

  @doc "Clears the inferred-orchestrator memo (for tests/ops)."
  def reset_inferred_orchestrator do
    :persistent_term.erase({__MODULE__, :inferred_orchestrator})
    :ok
  end

  # Memoized: this is a boot-time gap (no selection recorded yet), and `orchestrator/0`
  # is called per-deployment on hot paths — it must not hit the daemon every time. Once
  # a selection exists in Settings it wins outright, so leaving Swarm never needs this
  # cache invalidated. Only an answer is memoized: a daemon that could not be asked is
  # asked again next time.
  defp inferred_orchestrator do
    case :persistent_term.get({__MODULE__, :inferred_orchestrator}, nil) do
      nil ->
        with {:ok, module} <- orchestrator_on_daemon() do
          :persistent_term.put({__MODULE__, :inferred_orchestrator}, module)
          {:ok, module}
        end

      module ->
        {:ok, module}
    end
  end

  @doc """
  The orchestrator the daemon runs: Docker Swarm on a Swarm manager, Docker Engine on any
  other daemon that answers, `{:error, reason}` when it cannot be asked.

  Manager, not merely "in a swarm": a WORKER reports LocalNodeState "active" but has no
  control plane, so choosing DockerSwarm there would fail every deploy with "This node is
  not a swarm manager".
  """
  @spec orchestrator_on_daemon() :: {:ok, module()} | {:error, term()}
  def orchestrator_on_daemon do
    case Network.swarm_manager() do
      {:ok, true} -> {:ok, Homelab.Orchestrators.DockerSwarm}
      {:ok, false} -> {:ok, Homelab.Orchestrators.DockerEngine}
      {:error, reason} -> {:error, reason}
    end
  end

  defp platform_default("max_apps", default), do: default || 5
  defp platform_default("max_memory_mb", default), do: default || 2048
  defp platform_default("backup_retention_days", default), do: default || 30
  defp platform_default(_, default), do: default
end
