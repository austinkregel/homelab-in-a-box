defmodule Homelab.Deployments.SpecBuilder do
  @moduledoc """
  Converts an AppTemplate + Tenant + user overrides into a fully resolved
  orchestrator-agnostic service spec.

  This module enforces tenant isolation invariants:
  - Volume paths are scoped to the tenant slug
  - Networks are scoped to the tenant slug
  - OIDC env vars are injected when auth_integration is true
  - Required env vars are validated

  ## Network model

  Two networks, by role:

    * **App network** (`homelab_tenant_<tenant>`) — a PRIVATE, tenant-scoped network
      that every container in the tenant sits on. This is where a web tier reaches
      its datastores. Traefik joins it only to be scraped by the observability stack
      (`Infrastructure.sync_traefik_tenant_networks/0`), and routes only what asks for
      it, so a datastore on it is not publicly reachable. It is each container's primary
      `NetworkMode`.
    * **Route network** (`Homelab.Deployments.RouteNetwork`, `homelab_route_<id>`) — a
      network of one deployment's own, shared with Traefik only. A deployment with a
      route, HTTP or TCP, is additionally attached to it by the orchestrator. The routing
      label (`traefik.swarm.network` under Swarm, `traefik.docker.network` otherwise —
      never both) points here so Traefik resolves the backend over it.

  So: `web` is dual-homed (app net + its route net); a `:service` datastore with no TCP
  route stays on the app net only. Sharing a datastore across apps is done by
  multi-homing it onto the consuming app's network — never by exposing it publicly.

  No deployment is attached to the system network (`Infrastructure.internal_network/0`),
  which carries HIAB, its databases, the registries and Traefik: every container on a
  network can reach every port of every other one there.

  ### Host networking

  `:host_network` opts out of the model above entirely: the container is placed in the
  HOST's network namespace (`network: "host"`, `host_network: true`), which is what an
  app needing broadcast/multicast discovery (Home Assistant, Plex, Jellyfin, AdGuard,
  anything doing mDNS/SSDP/DHCP) actually requires — a published port forwards unicast
  TCP and drops the discovery traffic on the floor.

  The spec that comes out is deliberately *narrower*, because the daemon rejects every
  one of these alongside host networking rather than ignoring them:

    * `ports: []` — there is no mapping to make; the container listens on the host's
      ports directly. Docker discards `PortBindings` in host mode with a warning.
    * `network_aliases: []` — a network-scoped alias is a user-defined-network feature.
    * no route/bridge attachment — a container in the host namespace has no endpoint
      on any other network and cannot be connected to one.

  That last point is why host networking is exclusive with the proxy modes and not a
  flag on top of them: Traefik's Docker provider has no backend IP to route to.
  """

  alias Homelab.Deployments.Deployment
  alias Homelab.Deployments.Access
  alias Homelab.Deployments.Environment
  alias Homelab.Deployments.GpuSpec
  alias Homelab.Deployments.Netns
  alias Homelab.Deployments.RouteNetwork
  alias Homelab.Infrastructure.CertResolver

  @type image_source :: Homelab.Deployments.ImageOrigin.source()

  @type service_spec :: %{
          service_name: String.t(),
          image: String.t(),
          image_source: image_source(),
          user: String.t() | nil,
          env: map(),
          volumes: [map()],
          ports: [map()],
          network: String.t(),
          host_network: boolean(),
          capabilities_add: [String.t()],
          capabilities_drop: [String.t()],
          devices: [map()],
          sysctls: map(),
          labels: map(),
          replicas: pos_integer(),
          restart_policy: String.t(),
          restarts_allowed: pos_integer() | nil,
          memory_limit: pos_integer(),
          cpu_limit: pos_integer(),
          tenant_id: String.t(),
          deployment_id: String.t()
        }

  @type image_spec :: %{image: String.t(), image_source: image_source()}

  @doc """
  The image a deployment runs and whether it must come from a registry: the part of
  `build/1`'s spec that `orchestrator.pull/1` reads, and the values `build/1` puts in
  it.

  It needs nothing to be running. `build/1` refuses a netns child whose donor has no
  container yet, but that child's image is known, and a stack release pulls it before
  the donor is (re)created.
  """
  @spec image_spec(Deployment.t()) :: image_spec()
  def image_spec(%Deployment{} = deployment) do
    %{
      image: Access.effective_image(deployment),
      # Whether this image MUST come from a registry. Decides what a failed pull
      # means -- see image_source/2.
      image_source: image_source(deployment, deployment.app_template)
    }
  end

  @doc """
  The orchestrator spec for `deployment`, or why it cannot be built.

  Its TLS routers name the ACME resolver on `Infrastructure.acme_ready?/0`'s answer
  (`Homelab.Infrastructure.CertResolver`). That answer looks the base domain up in public
  DNS. Pass it as `acme_ready?: boolean` to build without asking, as a caller holding a
  database transaction must; without the option, `build/2` asks when the spec has a TLS
  router.
  """
  @spec build(Deployment.t(), keyword()) :: {:ok, service_spec()} | {:error, term()}
  def build(%Deployment{} = deployment, opts \\ []) do
    opts = Keyword.validate!(opts, [:acme_ready?])
    template = deployment.app_template
    tenant = deployment.tenant

    with {:ok, stored_env} <- Environment.layers(deployment),
         :ok <- validate_required_env(template, stored_env),
         {:ok, netns_donor} <- resolve_netns_donor(deployment) do
      # Access model: only :host binds host ports; proxy/:service never do, and
      # :host_network has nothing to bind — it is already on the host's ports.
      service_mode? = Access.effective_exposure(deployment) == :service
      host_network? = Access.host_network_mode?(deployment)
      netns_child? = netns_donor != nil

      # Whatever lives in THIS deployment's namespace. A donor carries its children's
      # routes, because a child has no endpoint for Traefik to discover — see the
      # netns section of the moduledoc.
      netns_children = if netns_child?, do: [], else: Netns.children(deployment)
      routed_children = Enum.filter(netns_children, &routed?/1)

      ports = host_bindings(deployment)

      # Network model (see moduledoc): the PRIMARY network is the tenant-scoped
      # PRIVATE app network — web ↔ its datastores talk here, and nothing is routed
      # over it. A routed deployment is *additionally* attached to its own ROUTE
      # network by the orchestrator, which Traefik shares and the routing label below
      # names; a datastore with no route stays on the app network only.
      #
      # `:host_network` replaces the primary with Docker's predefined `host` network:
      # no tenant isolation, because there is no network to isolate it on.
      #
      # A netns CHILD replaces it with the donor's namespace. It then has no network of
      # its own at all — hence the narrowed spec below, and the donor carrying its route.
      primary_network =
        cond do
          netns_child? -> Netns.network_mode(netns_donor)
          host_network? -> "host"
          true -> tenant_network(tenant)
        end

      %{bridge: bridge_networks, label: routing_network, routing: routing_networks} =
        network_roles(deployment, routed_children, host_network?)

      base_labels = build_labels(template, tenant, deployment)

      # A child emits NO routing labels of its own: Traefik would resolve it to an
      # endpoint that does not exist and the workload would be skipped. Its labels are
      # built onto the donor instead, one set per routed child.
      routing_labels =
        if netns_child? do
          %{}
        else
          deployment
          |> build_routing_labels(routing_network)
          |> Map.merge(tcp_route_labels(deployment, routing_network))
          |> Map.merge(children_routing_labels(routed_children, routing_network))
          |> with_cert_resolver(opts)
        end

      gpu = GpuSpec.parse(Access.effective_resource_limits(deployment))
      %{image: image, image_source: source} = image_spec(deployment)

      spec = %{
        service_name: service_name(tenant, template),
        image: image,
        image_source: source,
        # Preserve the adopted container's uid:gid (never chown adopted data). nil
        # for greenfield deploys, which run as the image's default user.
        user: template.user,
        env: build_env(template, tenant, stored_env, gpu, donor_env(deployment, netns_children)),
        volumes: build_volumes(template, tenant, Access.effective_volumes(deployment)),
        ports: ports,
        network: primary_network,
        bridge_networks: bridge_networks,
        # The networks the ORCHESTRATOR must attach this container to so Traefik can
        # reach it: its route network, for anything that carries a route. Stated outright
        # rather than rediscovered by the drivers from the labels.
        routing_networks: routing_networks,
        # The container lives in the HOST's network namespace. The drivers read this
        # rather than string-matching the network name, and it is what tells them to
        # skip everything host mode forbids (see moduledoc).
        host_network: host_network?,
        # The container lives in ANOTHER CONTAINER's network namespace. Read by the
        # drivers for the same reason as `host_network`: it is what tells them to skip
        # the port bindings, the NetworkingConfig and the route attach that the daemon
        # rejects outright next to a container network mode rather than ignoring.
        netns_child: netns_child?,
        netns_parent_id: netns_donor && netns_donor.id,
        # Extra names this container answers to on its network. Adoption fills these with
        # the original's compose service name, so the rest of the stack keeps resolving it.
        network_aliases: network_aliases(deployment, host_network?, netns_child?),
        # nil = the image's default. Adoption sets these to what the original actually ran.
        command: Access.effective_command(deployment),
        entrypoint: Access.effective_entrypoint(deployment),
        # Kernel privileges. Like the GPU, these are INTENT rather than an API payload:
        # the Engine passes a device straight through, Swarm cannot pass one at all and
        # refuses rather than pretending. Capabilities and sysctls both drivers can do.
        capabilities_add: Access.effective_capabilities_add(deployment),
        capabilities_drop: Access.effective_capabilities_drop(deployment),
        devices: Access.effective_devices(deployment),
        sysctls: Access.effective_sysctls(deployment),
        labels: Map.merge(base_labels, routing_labels),
        replicas: Access.effective_replicas(deployment),
        restart_policy: Access.effective_restart_policy(deployment),
        restarts_allowed: Access.restarts_allowed(deployment),
        memory_limit: memory_limit_bytes(Access.effective_resource_limits(deployment)),
        cpu_limit: cpu_limit_nanocpus(Access.effective_resource_limits(deployment)),
        # Vendor INTENT, not an API payload: Engine passes the device directly, Swarm
        # can only reserve a generic resource and let a runtime hook inject it. The
        # drivers translate. nil = no GPU.
        gpu: gpu,
        tenant_id: to_string(tenant.id),
        deployment_id: to_string(deployment.id),
        service_mode: service_mode?,
        # Probes the SAME port the proxy forwards to. If the routed port is wrong,
        # the container fails its healthcheck at deploy time instead of coming up
        # "healthy" and quietly serving 502s through Traefik.
        health_check:
          build_health_check(
            Access.effective_health_check(deployment),
            routed_port(deployment),
            backend_scheme(deployment)
          )
      }

      {:ok, spec}
    end
  end

  # Meaningless — and rejected by the daemon — on the host network or in another
  # container's, neither of which has an endpoint to register a name on.
  defp network_aliases(_deployment, true = _host_network?, _netns_child?), do: []
  defp network_aliases(_deployment, _host_network?, true = _netns_child?), do: []

  defp network_aliases(deployment, _host_network?, _netns_child?),
    do: Access.effective_network_aliases(deployment)

  # The deployment whose namespace this one must join, if any.
  #
  # Fails LOUDLY when the donor has no container yet. A create naming a container id
  # that does not exist produces a container the daemon will never start ("cannot join
  # network of a non running container"), and the app is then down with an error that
  # points at the wrong thing. Release ordering (`deploy_release/2` puts the donor in
  # first and awaits it healthy) is what normally prevents this; if it did not hold,
  # that is a bug worth surfacing rather than a container worth creating.
  defp resolve_netns_donor(%Deployment{network_parent_id: nil}), do: {:ok, nil}

  defp resolve_netns_donor(%Deployment{} = deployment) do
    case Netns.donor(deployment) do
      nil ->
        {:error, {:netns_donor_missing, deployment.network_parent_id}}

      %Deployment{external_id: nil} = donor ->
        {:error, {:netns_donor_not_running, donor.id}}

      donor ->
        {:ok, donor}
    end
  end

  # Which networks this container needs, and which one Traefik resolves its backends on.
  #
  #   * `bridge` — a donor with a routed child must be reachable BY TRAEFIK on its route
  #     network, because the child's route resolves to the donor's address. This is the
  #     one real use of `bridge_networks` for a deployment, and what tells the Engine to
  #     keep the donor's default route off that network.
  #
  #   * `label` — the ONE network named in `traefik.docker.network`. That label is
  #     per-container, so every router the container carries shares the answer: the
  #     deployment's own route network. A host-network container has no endpoint on any
  #     network Traefik could name.
  #
  #   * `routing` — what the orchestrator attaches: the same network, when there is a
  #     route to carry.
  defp network_roles(deployment, routed_children, host_network?) do
    route_network = RouteNetwork.name(deployment)
    has_endpoint? = not host_network? and not Netns.child?(deployment)
    routed? = routed?(deployment) or routed_children != []

    %{
      bridge: if(routed_children == [], do: [], else: [route_network]),
      label:
        if(host_network?, do: Homelab.Infrastructure.internal_network(), else: route_network),
      routing: if(has_endpoint? and routed?, do: [route_network], else: [])
    }
  end

  @doc """
  Whether `deployment`'s own container is one Traefik reaches: it has a route of its own,
  HTTP or TCP, or it is a netns donor carrying a child's. Those are the deployments with a
  route network (`RouteNetwork`).

  False for a netns child, whose donor carries its route, and for a host-network
  deployment, which has no endpoint to attach. Needs `app_template`; the children are read
  when they are not preloaded.
  """
  @spec carries_route?(Deployment.t()) :: boolean()
  def carries_route?(%Deployment{} = deployment) do
    not Netns.child?(deployment) and not Access.host_network_mode?(deployment) and
      (routed?(deployment) or Enum.any?(Netns.children(deployment), &routed?/1))
  end

  # Whether this deployment has any route at all, HTTP or TCP: whether it needs a route
  # network, and whether a netns child's labels are worth building onto its donor.
  defp routed?(%Deployment{} = child), do: http_routed?(child) or tcp_routed?(child)

  defp http_routed?(%Deployment{domain: domain} = child)
       when is_binary(domain) and domain != "",
       do: Access.proxy_mode?(child)

  defp http_routed?(_child), do: false

  defp tcp_routed?(%Deployment{} = deployment), do: tcp_routes(deployment) != []

  # `:sso_protected` never gets TCP labels, whatever the column holds. The changeset
  # rejects the combination, but rows written before that validation, and anything
  # reaching the schema through the API, both exist -- and a route dropped here is a
  # support ticket while a route emitted here is an unauthenticated database.
  defp tcp_routes(%Deployment{} = deployment) do
    if Access.protected?(deployment) and Access.effective_exposure(deployment) == :sso_protected do
      []
    else
      deployment |> Map.get(:tcp_routes) |> List.wrap() |> Enum.filter(&valid_tcp_route?/1)
    end
  end

  defp valid_tcp_route?(%{"host" => host, "port" => port})
       when is_binary(host) and host != "" and is_integer(port),
       do: true

  defp valid_tcp_route?(_route), do: false

  # A routed child's Traefik labels, built onto the DONOR.
  #
  # This is the whole trick: the child has no IP, but its ports ARE the donor's ports,
  # and the donor is on its route network. So the label set is exactly what the
  # child would have emitted for itself — the same rule, middlewares, stickiness and
  # extra routes — carried by the container Traefik can actually resolve.
  #
  # Router names derive from each child's DOMAIN, so two children never collide; two
  # children on one domain is a configuration the operator has to resolve anyway.
  defp children_routing_labels(routed_children, routing_network) do
    Enum.reduce(routed_children, %{}, fn child, acc ->
      acc
      |> Map.merge(build_routing_labels(child, routing_network))
      |> Map.merge(tcp_route_labels(child, routing_network))
    end)
  end

  # Every TLS router in `labels` names the `letsencrypt` resolver, or none does, on the
  # readiness the caller passed, or asked once per spec when it passed none.
  defp with_cert_resolver(labels, opts) do
    case Keyword.fetch(opts, :acme_ready?) do
      {:ok, acme_ready?} -> CertResolver.name_on_tls_routers(labels, acme_ready?)
      :error -> CertResolver.name_on_tls_routers(labels)
    end
  end

  # Whether the image MUST be pulled, which is what a failed pull means. See
  # `Homelab.Deployments.ImageOrigin`.
  #
  # Read from the template's recorded `image_origin`, never from its `source`. An adopted
  # or Workbench-built image used to be treated as host-only by label, so when it was in
  # fact pullable (an adopted `nginx:latest`, a build pushed to the self-hosted registry)
  # a failed pull deployed the host's older copy and reported it as done.
  #
  # An explicit image_override forces `:registry` whatever the template says. An
  # operator who names a ref wants THAT ref; silently running a stale local image is
  # never the right answer, including when upgrading an adopted app off its adopted image.
  defp image_source(deployment, template) do
    cond do
      Access.image_overridden?(deployment) -> :registry
      template.image_origin in [:registry, :host_only] -> template.image_origin
      true -> {:undetermined, template.id}
    end
  end

  @doc """
  True when a template declares a usable healthcheck — an explicit command
  (`"test"`/`"command"`) or a non-empty HTTP `"path"`. An empty path (used by
  non-HTTP services that omit a check) does NOT count; those fall back to a
  running-and-stable readiness window. Never guesses an HTTP probe.
  """
  def declares_healthcheck?(%{health_check: hc}), do: declares_healthcheck?(hc)
  def declares_healthcheck?(hc) when is_map(hc), do: health_test(hc, nil, "http") != nil
  def declares_healthcheck?(_), do: false

  @doc """
  Builds a Docker `Healthcheck` payload from a declared healthcheck map, or `nil`
  when none is declared. HTTP `path` checks become a `wget`/`curl` probe against
  the routed port; `test`/`command` checks pass through.

  `scheme` is the deployment's `backend_scheme/1`. A path probe that assumed plaintext
  against a TLS-terminating app got the same `400 Bad Request` Traefik did, one layer
  down and reported as an unhealthy container — so an operator who fixed their routing
  would watch the deployment fail anyway, for what looks like an unrelated reason.
  """
  def build_health_check(health_check, port, scheme \\ "http") do
    hc = health_check || %{}

    case health_test(hc, port, scheme) do
      nil ->
        nil

      test ->
        %{
          "Test" => test,
          "Interval" => seconds_to_ns(hc["interval"] || 30),
          "Timeout" => seconds_to_ns(hc["timeout"] || 10),
          "Retries" => hc["retries"] || 3,
          "StartPeriod" => seconds_to_ns(hc["start_period"] || 10)
        }
    end
  end

  defp health_test(hc, port, scheme) do
    cond do
      is_list(hc["test"]) and hc["test"] != [] ->
        hc["test"]

      is_binary(hc["command"]) and hc["command"] != "" ->
        ["CMD-SHELL", hc["command"]]

      is_binary(hc["path"]) and hc["path"] != "" and not is_nil(port) ->
        url = "#{scheme}://localhost:#{port}#{hc["path"]}"

        [
          "CMD-SHELL",
          "wget -qO- #{probe_flags(scheme, :wget)}#{url} >/dev/null 2>&1 || " <>
            "curl -fsS #{probe_flags(scheme, :curl)}#{url} >/dev/null 2>&1 || exit 1"
        ]

      is_binary(hc["path"]) and hc["path"] != "" ->
        # `declares_healthcheck?/1` calls this with port=nil just to detect intent.
        ["CMD-SHELL", "true"]

      true ->
        nil
    end
  end

  # The probe dials `localhost`, so a certificate issued for the app's real hostname
  # never matches it and a self-signed one has no chain to follow. Same hop, same
  # reasoning as the proxy's transport — there is nothing here to verify.
  defp probe_flags("https", :wget), do: "--no-check-certificate "
  defp probe_flags("https", :curl), do: "-k "
  defp probe_flags(_scheme, _tool), do: ""

  defp seconds_to_ns(seconds) when is_integer(seconds), do: seconds * 1_000_000_000
  defp seconds_to_ns(_), do: 30_000_000_000

  @doc """
  Builds a service name from tenant and template slugs.
  The result is always a valid Docker service name.
  """
  def service_name(tenant, template) do
    "homelab_#{sanitize(tenant.slug)}_#{sanitize(template.slug)}"
  end

  # `deployment_network/2` and `deployment_network_for/2` are gone.
  #
  # They named `homelab_<tenant>_<app>_net`, a per-deployment network that NOTHING was
  # ever attached to — the moduledoc above called it vestigial and retained it only for
  # `publish`/`unpublish`. Those now attach and detach the WORKLOAD from the shared
  # ingress network, which is what actually decides reachability, so the last reason to
  # compute the name is gone. Keeping it would leave a plausible-looking helper that
  # silently does nothing, which is the bug class this pass exists to remove.

  @doc """
  The name another container on the tenant network reaches `deployment` at.

  Its own service name, normally. For a netns CHILD, the DONOR's — and that difference
  is the whole point of the function.

  A child is created with `NetworkMode: container:<donor>` and therefore has no network
  membership, no DNS entry and no address of its own (see the moduledoc's network model).
  Its ports answer on the DONOR's address, which is the same reason the donor carries a
  child's Traefik labels rather than the child carrying its own.

  So anything dialling a netns child by `service_name/2` is dialling a name Docker will
  not resolve. That is not a connection error an operator can act on — it reads as the
  datastore being down — which is why the resolution belongs here rather than in each
  caller's error handling.

  Returns `nil` for a child whose donor cannot be loaded, so a caller can say that
  plainly instead of falling back to a name that cannot work.
  """
  def reachable_service_name(%Deployment{} = deployment) do
    if Netns.child?(deployment) do
      # Matched on `slug` rather than on `%{}`, which an unloaded association satisfies:
      # `%Ecto.Association.NotLoaded{}` is a struct and so matches `%{}` happily, and the
      # `nil` this clause exists to return would instead be a `KeyError` from inside
      # `service_name/2`. The key named here is the one that function actually reads.
      case Netns.donor(deployment) do
        %Deployment{tenant: %{slug: _} = tenant, app_template: %{slug: _} = template} ->
          service_name(tenant, template)

        _ ->
          nil
      end
    else
      service_name(deployment.tenant, deployment.app_template)
    end
  end

  @tenant_network_prefix "homelab_tenant_"

  @doc """
  Builds the tenant-scoped network name used to bridge related deployments.
  """
  def tenant_network(tenant) do
    @tenant_network_prefix <> sanitize(tenant.slug)
  end

  @doc "Whether `network` is the network of some space."
  @spec tenant_network?(String.t()) :: boolean()
  def tenant_network?(network), do: String.starts_with?(network, @tenant_network_prefix)

  defp sanitize(slug) do
    slug
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_.-]/, "_")
  end

  # What the template says, then what HIAB works out for this container, then what was set
  # on the deployment, by the operator or by HIAB (generated and adopted credentials). See
  # `EnvVar` for the values from a compose file.
  #
  # The deployment's own values are merged here, at the seam that every `build/2` caller
  # shares, so no way of deploying a container can leave its passwords out.
  defp build_env(template, tenant, stored_env, gpu, donor_env) do
    oidc_env = if template.auth_integration, do: oidc_env_vars(tenant, template), else: %{}

    (template.default_env || %{})
    |> Map.merge(stored_env.compose)
    |> Map.merge(oidc_env)
    |> Map.merge(gpu_env(gpu))
    |> Map.merge(donor_env)
    |> Map.merge(stored_env.set)
  end

  @doc """
  The env a network donor needs so its children are actually reachable.

  Sharing a namespace is generic; making the shared namespace USABLE is not. Gluetun
  runs a kill-switch firewall that drops everything not bound for the tunnel, so:

    * `FIREWALL_INPUT_PORTS` — without a child's port here, Traefik's connection to the
      donor is dropped on arrival. The symptom is a 502 with nothing in any log, and it
      is by a wide margin the most common way this pattern fails.
    * `FIREWALL_OUTBOUND_SUBNETS` — without the Docker subnets here the request arrives
      and the REPLY is dropped, which looks like a hung request rather than a blocked one.

  Both are derivable from what the plane already knows: its children's ports and the
  networks it created. Gated on `netns_donor_kind` so this stays image-specific
  knowledge about gluetun rather than something imposed on every donor, and merged
  BEFORE what is set on the deployment, so an operator who writes them by hand always wins.
  """
  def donor_env(
        %Deployment{app_template: %{netns_donor_kind: "gluetun"}} = donor,
        netns_children
      )
      when netns_children != [] do
    ports =
      netns_children
      |> Enum.flat_map(&Netns.declared_ports/1)
      |> Enum.uniq()
      |> Enum.sort()

    subnets =
      [tenant_network(donor.tenant), RouteNetwork.name(donor)]
      |> Enum.flat_map(&Homelab.Docker.Network.subnets/1)
      |> Enum.uniq()

    %{}
    |> put_unless_empty("FIREWALL_INPUT_PORTS", Enum.join(ports, ","))
    |> put_unless_empty("FIREWALL_OUTBOUND_SUBNETS", Enum.join(subnets, ","))
  end

  def donor_env(_donor, _netns_children), do: %{}

  defp put_unless_empty(map, _key, ""), do: map
  defp put_unless_empty(map, key, value), do: Map.put(map, key, value)

  # The visible-devices var is what the vendor runtime hook actually reads to decide
  # which GPUs to inject. Under Swarm it is the ONLY injection mechanism (the generic
  # resource merely schedules the task onto a GPU node), so it is not optional there.
  #
  # Merged BEFORE what is set on the deployment, so an operator can still pin a device by
  # hand without us clobbering them on the next save.
  defp gpu_env(nil), do: %{}

  defp gpu_env(gpu) do
    {key, value} = GpuSpec.visible_devices_env(gpu)
    %{key => value}
  end

  defp oidc_env_vars(tenant, template) do
    domain = Homelab.Config.base_domain()

    %{
      "OIDC_CLIENT_ID" => "homelab_#{tenant.slug}_#{template.slug}",
      "OIDC_ISSUER" => "https://auth.#{domain}/application/o/#{template.slug}/",
      "OIDC_REDIRECT_URI" => "https://#{template.slug}.#{tenant.slug}.#{domain}/callback"
    }
  end

  @doc """
  The mounts `build/1` gives this deployment's container, each with the volume or folder
  it resolves to. Read from the struct (with `app_template` and `tenant` loaded), so a
  deployment whose full spec cannot be built still has an answer.
  """
  def volumes(%Deployment{app_template: template, tenant: tenant} = deployment),
    do: build_volumes(template, tenant, Access.effective_volumes(deployment))

  defp build_volumes(template, tenant, volumes) do
    volumes
    |> List.wrap()
    |> Enum.map(fn vol ->
      container_path = vol["container_path"] || vol["path"] || "/data"

      # Carried through to both drivers. A mount the operator made read-only stays
      # read-only; omitting it is what silently widened adopted mounts to writable.
      read_only = vol["read_only"] in [true, "true"]

      case vol["source"] do
        source when is_binary(source) and source != "" ->
          # Adoption passthrough: reference an existing/managed volume by name, or
          # a `type: "bind"` at a host path, exactly as captured — do not compute a
          # synthetic tenant-scoped name that would shadow the real data.
          %{
            source: source,
            target: container_path,
            type: vol["type"] || "volume",
            read_only: read_only
          }

        _ ->
          %{
            source: volume_name(tenant.slug, template.slug, container_path),
            target: container_path,
            type: "volume",
            read_only: read_only
          }
      end
    end)
  end

  @doc """
  The named volume a blank-`source` volume row resolves to.

  Public because the join is only correct if it is computed the same way twice: the
  storage view has to match a live Docker volume back to the deployment that mounts it,
  and a deployment that never named its volume is stored with `source: nil`. Re-deriving
  the name there from a copy of this rule is how the two drift.
  """
  @spec volume_name(String.t(), String.t(), String.t()) :: String.t()
  def volume_name(tenant_slug, app_slug, container_path) do
    path_slug =
      container_path
      |> String.trim_leading("/")
      |> String.replace(~r/[^a-z0-9]+/i, "-")
      |> String.trim("-")

    "homelab-#{sanitize(tenant_slug)}-#{sanitize(app_slug)}-#{path_slug}"
  end

  @doc """
  The host port bindings `build/1` gives this deployment's container: one map per bound
  port with `internal`, `external`, `role`, `protocol` and `host_ip`.

  A netns child binds nothing, because its ports answer on its donor's address. Read
  from the struct alone (with `app_template` loaded) and never from the database, so a
  page can ask on every render which ports reach the host without the proxy.
  """
  def host_bindings(%Deployment{} = deployment) do
    if Netns.child?(deployment), do: [], else: build_ports(deployment)
  end

  # Which ports reach the host.
  #
  # :host binds every port marked published — that mode's whole meaning.
  #
  # Proxy modes bind published ports TOO, minus the ones the proxy is guarding. They
  # used to bind nothing at all, on the reasoning that a deployment is reached exactly
  # one way. That reasoning holds for the port Traefik forwards to and nowhere else: a
  # git server answers HTTP on 3000 and SSH on 22, and only the first of those is a
  # thing a reverse proxy can carry. "Proxy XOR host" forced the operator to give up
  # the route to publish the port, and the app is not reachable both ways in any sense
  # that matters — it is reachable one way per PORT.
  #
  # What must never happen is the original bypass: reaching a PROTECTED app on the host
  # without passing the forwardAuth or ip allowlist Traefik applies. That is a property
  # of the guarded backend ports specifically, so that is what `drop_guarded_ports/2`
  # removes — see it for which ports count and why public is not among them.
  #
  # :service is internal by definition, and :host_network binds nothing for the opposite
  # reason to everything above: the container is ALREADY on the host's ports. Emitting a
  # binding there is not a smaller version of the same thing — the daemon discards it,
  # and a spec that claimed a mapping would have the UI show a host port that no rule
  # anywhere actually created.
  defp build_ports(%Deployment{} = deployment) do
    cond do
      Access.host_mode?(deployment) ->
        bind_host_ports(deployment)

      Access.proxy_mode?(deployment) ->
        deployment |> bind_host_ports() |> drop_guarded_ports(deployment)

      true ->
        []
    end
  end

  # The bypass guard, and the ONLY thing left of "proxy XOR host".
  #
  # A protected deployment carries a forwardAuth (SSO) or an ip allowlist (private) as
  # Traefik middleware. Middleware sits on the ROUTER, so it only runs for traffic that
  # arrived through Traefik — publishing the backend port on the host puts the very same
  # socket on the LAN with no middleware in front of it, which is not a weaker version of
  # the protection but the absence of it. So on a protected deployment the guarded ports
  # are dropped from the bindings even when explicitly published.
  #
  # "Guarded" is every port some router of this deployment forwards to — the routed port
  # plus the extra-route and additional-domain backends — for the same reason the shared
  # test "no router the spec emits escapes the protection the base router carries" exists:
  # a second router is a second door onto a port, so a port is only unguarded if NO door
  # opens onto it. A git server's 22 has no router pointing at it and publishes fine.
  #
  # :public is deliberately not filtered. There is no middleware to bypass, so the
  # rationale simply does not reach it, and dropping a port the operator explicitly asked
  # for needs a reason better than symmetry. (It does mean the app answers on the host
  # without TLS; the Settings page says so at the checkbox rather than silently deciding.)
  defp drop_guarded_ports(bindings, deployment) do
    if Access.protected?(deployment) do
      guarded = guarded_backend_ports(deployment)
      Enum.reject(bindings, &MapSet.member?(guarded, &1.internal))
    else
      bindings
    end
  end

  @doc """
  Every container port some router of this deployment forwards to, as strings to match
  the `internal` a binding carries.

  Mirrors how `proxy_labels/3`, `extra_route_labels/3` and `additional_domain_labels/2`
  each choose their backend, including the fallback to the routed port when an alias
  names no port of its own. Note this answers "does a router point here", NOT "is it
  protected" — `drop_guarded_ports/2` asks `Access.protected?/1` separately, because a
  public deployment's backend ports are routed and guarded by nothing.

  Public so the Settings page can warn about a port it is about to lose before the save
  rather than after it. Deciding this twice is how the warning and the spec drift.
  """
  def guarded_backend_ports(%Deployment{} = deployment) do
    default = routed_port(deployment)

    extra =
      deployment
      |> Map.get(:extra_routes)
      |> List.wrap()
      |> Enum.filter(&is_integer(&1["port"]))
      |> Enum.map(&to_string(&1["port"]))

    aliases =
      deployment
      |> Map.get(:additional_domains)
      |> List.wrap()
      |> Enum.filter(&(is_binary(&1["host"]) and &1["host"] != ""))
      |> Enum.map(&additional_backend_port(&1["port"], default))

    # A TCP router is a door onto a port exactly as an HTTP router is. On a `:private`
    # deployment that door carries an ip allowlist, so publishing the same port on the
    # host would put the identical socket on the LAN with nothing in front of it — the
    # bypass this whole function exists to describe.
    tcp =
      deployment
      |> tcp_routes()
      |> Enum.map(&to_string(&1["port"]))

    MapSet.new([default | extra ++ aliases ++ tcp])
  end

  defp bind_host_ports(deployment) do
    Access.effective_ports(deployment)
    |> Enum.filter(fn port -> port["published"] == true end)
    |> Enum.map(fn port ->
      internal = to_string(port["internal"] || port["container_port"])

      external =
        to_string(
          port["external"] || port["host_port"] || port["internal"] || port["container_port"]
        )

      role = port["role"] || Homelab.Catalog.Enrichers.PortRoles.infer(internal)

      %{
        internal: internal,
        external: external,
        role: role,
        protocol: Access.port_protocol(port),
        # The INTERFACE this port is published on. nil = every interface, Docker's
        # default. Preserving it is what stops an adopted `127.0.0.1:` binding — a
        # database the operator deliberately kept host-local — from being republished
        # on the LAN.
        host_ip: port["host_ip"]
      }
    end)
  end

  defp build_labels(template, tenant, deployment) do
    base = %{
      "homelab.managed" => "true",
      "homelab.tenant" => tenant.slug,
      "homelab.app" => template.slug,
      "homelab.deployment_id" => to_string(deployment.id),
      "homelab.exposure" => to_string(Access.effective_exposure(deployment))
    }

    # Adopted deployments carry `homelab.adopted=true` so the reconciler's
    # orphan-sweep exemption holds across restarts/recreates, not just at cutover.
    if template.source == "adopted" do
      Map.put(base, "homelab.adopted", "true")
    else
      base
    end
  end

  defp validate_required_env(template, stored_env) do
    case Environment.missing_required(template, Map.merge(stored_env.compose, stored_env.set)) do
      [] -> :ok
      keys -> {:error, {:missing_required_env, keys}}
    end
  end

  # A Traefik route is emitted only for a proxy access mode WITH a domain. A
  # :host or :service deployment is never proxied, even if a stray domain is set,
  # so there are no dead routes.
  defp build_routing_labels(%Deployment{domain: domain} = deployment, network)
       when is_binary(domain) and domain != "" do
    if Access.proxy_mode?(deployment) do
      deployment |> proxy_labels(domain, network) |> name_router_owner(deployment)
    else
      %{}
    end
  end

  defp build_routing_labels(_deployment, _network), do: %{}

  # Which deployment each HTTP router is for: a workload that shares its network carries
  # those of several, and keeps them when one of these is changed or deleted
  # (`unguarded_apps/2`).
  #
  # Outside the `homelab.` prefix, which on Docker Swarm is copied to the task containers:
  # there a changed route would replace the tasks.
  @router_owner "homelab-router."

  defp name_router_owner(labels, %Deployment{id: id}) do
    for %{name: name} <- http_routers(labels),
        into: labels,
        do: {@router_owner <> name, to_string(id)}
  end

  defp proxy_labels(deployment, domain, network) do
    router = sanitize_domain(domain)
    port = routed_port(deployment)
    exposure = to_string(Access.effective_exposure(deployment))

    base = %{
      "traefik.enable" => "true",
      # A routed workload is multi-homed (its space's network + its route
      # network), so Traefik must be told which one to reach the backend on.
      #
      # Emit EXACTLY ONE of the provider-specific forms. Traefik does not ignore the
      # other provider's label — it rejects a workload carrying both outright
      # ("both Docker and Swarm labels are defined") and skips it, leaving the app
      # unrouted. Which one is right follows how the workload is deployed: a Swarm
      # service is discovered by the swarm provider, a plain container by the docker
      # one.
      network_label_key() => network,
      "traefik.http.routers.#{router}.rule" => "Host(`#{domain}`)",
      "traefik.http.routers.#{router}.entrypoints" => "web,websecure",
      "traefik.http.routers.#{router}.tls" => "true",
      # Named explicitly, ALWAYS -- not only when extra routes exist. Traefik auto-links
      # a router to a same-named service only while the workload defines exactly one.
      # The moment a second appears, every router must name its service or Traefik
      # rejects the whole workload and the app loses its WORKING route too. Emitting it
      # unconditionally means adding a route can never break the route that already
      # worked.
      "traefik.http.routers.#{router}.service" => router
    }

    base
    |> Map.merge(backend_labels(router, to_string(port), backend_scheme(deployment)))
    |> Map.merge(wildcard_cert_labels("http", router, domain))
    |> Map.merge(exposure_middleware_labels(router, exposure))
    |> Map.merge(sticky_labels(router, deployment))
    |> Map.merge(extra_route_labels(deployment, router, domain))
    |> Map.merge(additional_domain_labels(deployment, router))
  end

  # The plane already provisions exactly one wildcard: `Infrastructure.self_ingress_yaml/2`
  # asks for `main: <base_domain>` + `sans: *.<base_domain>`. So a host one label under the
  # base domain is covered by a certificate that already exists.
  #
  # A router carrying `certresolver` and no `tls.domains` makes Traefik read the domain off
  # the Host rule and order a SEPARATE single-name certificate for it — a fresh DNS-01
  # challenge, a fresh entry in acme.json, and another draw against Let's Encrypt's
  # per-registered-domain limit, for a name the wildcard already authenticates. Naming the
  # wildcard is what makes the router reuse it, and it is also what makes several routers
  # on the same wildcard share ONE ACME order instead of each opening their own.
  #
  # Matched on a LABEL boundary rather than a suffix. `downloads.example.com` ends with
  # `example.com` but is a SIBLING of `lab.example.com`, not a child of it; and a
  # wildcard covers exactly one label, so `a.b.lab.example.com` is not covered either.
  # Claiming coverage in either case would point the router at a certificate that does not
  # authenticate it, and the component that rejects that is the browser — after the route
  # is live.
  #
  # Written as "is this host exactly one label under THAT parent" and folded over the
  # configured parents, so nesting costs nothing: `example.com` and `lab.example.com`
  # can both be wildcards and each host lands on the right one. Because the rule is an
  # EXACT label count rather than a suffix, at most one parent can ever match a given
  # host — `downloads.lab.example.com` is one label under `lab.example.com` and two
  # under `example.com` — so the list needs no precedence rule and `find` is honest.
  # `kind` is the router namespace -- "http" or "tcp". A TCP router orders certificates
  # exactly the way an HTTP one does, and a database hostname sitting one label under a
  # configured wildcard must reuse that certificate rather than open its own ACME order.
  defp wildcard_cert_labels(kind, router, domain) do
    case Enum.find(Homelab.Config.wildcard_domains(), &covered_by_wildcard?(domain, &1)) do
      nil ->
        %{}

      parent ->
        %{
          "traefik.#{kind}.routers.#{router}.tls.domains[0].main" => parent,
          "traefik.#{kind}.routers.#{router}.tls.domains[0].sans" => "*.#{parent}"
        }
    end
  end

  @spec covered_by_wildcard?(term(), term()) :: boolean()
  defp covered_by_wildcard?(parent, parent)
       when is_binary(parent) and parent != "" do
    # The APEX is not one-label-under itself, but it IS the `main` name on the plane's
    # wildcard cert (`self_ingress_yaml/2` asks for `main: <base_domain>` + `*.<base>`).
    # An apex router (Synapse's `example.com/.well-known/matrix/*`) must reuse that cert,
    # not order a fresh single-name one. Because `wildcard_domains/0` is sorted
    # longest-first, this exact match is found before any shorter suffix, so the invariant
    # that at most one parent matches a host still holds.
    true
  end

  defp covered_by_wildcard?(domain, parent)
       when is_binary(domain) and is_binary(parent) and parent != "" do
    # Splitting on the FIRST dot is what enforces the single-label rule structurally:
    # the head is a label that cannot itself contain a dot, so `a.b.lab.example.com`
    # yields `"a"` + `"b.lab.example.com"` and simply fails to match the parent.
    case String.split(domain, ".", parts: 2) do
      [label, ^parent] -> label != ""
      _ -> false
    end
  end

  defp covered_by_wildcard?(_domain, _parent), do: false

  @doc """
  Every Traefik router/service name this deployment's labels define, with the host and
  path each one answers on.

  A proxied deployment is rarely one route. The base host is one; every `extra_routes`
  entry adds `<router>-<path>`, and every `additional_domains` entry adds a name of its
  own. Traefik meters each separately, so anything reading traffic for "this deployment"
  has to ask for all of them — reading only the base name reports a busy app as idle the
  moment its traffic arrives on a second host.

  Returns `[]` for a deployment with no proxied domain, which is the same condition under
  which `build_routing_labels/2` emits no routers at all. The names come from the same
  private helpers the label builders use, so the two cannot drift apart.

  Note these are BARE names. Traefik's own metrics and API qualify them with the provider
  that discovered them (`myapp@docker`); see `Homelab.System.TraefikMetrics.lookup/2`.
  """
  def route_names(%Deployment{domain: domain} = deployment)
      when is_binary(domain) and domain != "" do
    if Access.proxy_mode?(deployment) do
      router = sanitize_domain(domain)

      [%{name: router, host: domain, path: nil, kind: :primary}] ++
        extra_route_names(deployment, router, domain) ++
        additional_domain_names(deployment)
    else
      []
    end
  end

  def route_names(_deployment), do: []

  defp extra_route_names(deployment, router, domain) do
    deployment
    |> Map.get(:extra_routes)
    |> List.wrap()
    |> Enum.flat_map(fn route ->
      path = route["path_prefix"]
      port = route["port"]

      if is_binary(path) and is_integer(port) do
        [
          %{
            name: "#{router}-#{sanitize_path(path)}",
            host: domain,
            path: path,
            kind: :path
          }
        ]
      else
        []
      end
    end)
  end

  defp additional_domain_names(deployment) do
    deployment
    |> Map.get(:additional_domains)
    |> List.wrap()
    |> Enum.flat_map(fn entry ->
      host = entry["host"]
      path = entry["path_prefix"]

      if is_binary(host) and host != "" do
        [%{name: additional_router_name(host, path), host: host, path: path, kind: :host}]
      else
        []
      end
    end)
  end

  @doc """
  Routers + services for a deployment's `extra_routes` — a path on the same host that
  must reach a DIFFERENT container port.

  One backend port per workload holds until an app serves a second protocol from a
  second port. example.org does: Laravel on 8000, Reverb (websockets) on 6001, and the
  browser opens `wss://example.org/app` — port 443, path `/app`. The HTTP server does not
  speak the websocket protocol, so without a second route every handshake died on 8000.

  No priority label is set, deliberately. Traefik's default priority is the RULE LENGTH,
  and `Host(...) && PathPrefix(...)` is strictly longer than the bare `Host(...)` it
  extends — so the specific route always outranks the catch-all, by construction. An
  explicit number would have to be kept above whatever the base rule's length happens to
  be, which is a trap waiting for a longer domain.

  That priority is exactly why every extra router must ALSO carry the deployment's
  exposure middleware. Traefik applies middleware per ROUTER, so a `/app` router without
  `.middlewares` serves the same container with no forwardAuth and no IP allowlist —
  and because it outranks the base router, adding a websocket path to an `:sso_protected`
  app would not merely open a hole beside the front door, it would open one IN FRONT of
  it. The exposure is read from the deployment here rather than passed in, so there is no
  way to call this function and get an unguarded route.
  """
  def extra_route_labels(deployment, router, domain) do
    exposure = to_string(Access.effective_exposure(deployment))
    scheme = backend_scheme(deployment)

    deployment
    |> Map.get(:extra_routes)
    |> List.wrap()
    |> Enum.flat_map(fn route ->
      path = route["path_prefix"]
      port = route["port"]

      if is_binary(path) and is_integer(port) do
        name = "#{router}-#{sanitize_path(path)}"

        # Same host as the base router, so the same certificate. This router names the
        # resolver as well (`CertResolver`), and without this it would order a single-name
        # cert for a name the base router is already serving off the wildcard.
        [
          {"traefik.http.routers.#{name}.rule", "Host(`#{domain}`) && PathPrefix(`#{path}`)"},
          {"traefik.http.routers.#{name}.entrypoints", "web,websecure"},
          {"traefik.http.routers.#{name}.tls", "true"},
          {"traefik.http.routers.#{name}.service", name}
        ] ++
          Map.to_list(backend_labels(name, to_string(port), scheme)) ++
          Map.to_list(router_middleware_labels(name, router, exposure)) ++
          Map.to_list(wildcard_cert_labels("http", name, domain))
      else
        []
      end
    end)
    |> Map.new()
  end

  @doc """
  Routers + services for a deployment's `additional_domains` — a SECOND host, optionally
  scoped to a path, that must reach this same container.

  `extra_route_labels/3` is the mirror of this: a second PATH on the same host reaching a
  second port. This is a second HOST. Synapse is why routing needed both — the homeserver
  answers on `matrix.example.com`, but the delegation files that make user ids read
  `@you:example.com` have to be served from the APEX, `example.com/.well-known/matrix/*`,
  without handing the rest of the apex to Synapse. So each entry carries an optional
  `path_prefix` (scope the host to a path, leaving the rest of it free) and an optional
  `port` (a distinct backend — a sibling app inside a shared gluetun netns); `port` falls
  back to the deployment's routed port.

  The two invariants extra routes are built on hold here for the same reasons, and the
  shared test "no router the spec emits escapes the protection the base router carries"
  enforces the second across BOTH features:

    * Every router names its own service. Traefik auto-links a router to a same-named
      service only while the workload defines exactly one; the moment a second host
      appears, an unnamed base service would be rejected and take the working route down.

    * Every router carries the deployment's exposure middleware. Traefik applies
      middleware per ROUTER, so a host alias without it serves the container with no
      forwardAuth and no ip allowlist. Exposure is read from the deployment here rather
      than passed in — there is no way to call this and get an unguarded host.
  """
  def additional_domain_labels(deployment, base_router) do
    exposure = to_string(Access.effective_exposure(deployment))
    default_port = routed_port(deployment)
    scheme = backend_scheme(deployment)

    deployment
    |> Map.get(:additional_domains)
    |> List.wrap()
    |> Enum.flat_map(fn entry ->
      host = entry["host"]
      path = entry["path_prefix"]
      port = entry["port"]

      if is_binary(host) and host != "" do
        name = additional_router_name(host, path)
        backend = additional_backend_port(port, default_port)

        # The middleware DEFINITIONS live on the base router; this alias only references
        # them (owner = base_router), exactly as an extra path route does. And its cert
        # comes off the wildcard the host is covered by — including the apex, which is the
        # `main` name on the plane's own wildcard rather than a child of it.
        [
          {"traefik.http.routers.#{name}.rule", additional_rule(host, path)},
          {"traefik.http.routers.#{name}.entrypoints", "web,websecure"},
          {"traefik.http.routers.#{name}.tls", "true"},
          {"traefik.http.routers.#{name}.service", name}
        ] ++
          Map.to_list(backend_labels(name, backend, scheme)) ++
          Map.to_list(router_middleware_labels(name, base_router, exposure)) ++
          Map.to_list(wildcard_cert_labels("http", name, host))
      else
        []
      end
    end)
    |> Map.new()
  end

  # An explicit port on the entry is the gluetun case -- a sibling app behind the shared
  # netns. Absent, the alias reaches the same backend the base router does.
  defp additional_backend_port(port, _default) when is_integer(port), do: to_string(port)
  defp additional_backend_port(_port, default), do: default

  # A path-scoped host gets a name that includes the path, so the same host listed with
  # two different paths yields two distinct routers rather than one clobbering the other.
  defp additional_router_name(host, path) when is_binary(path) and path not in ["", "/"] do
    "#{sanitize_domain(host)}-#{sanitize_path(path)}"
  end

  defp additional_router_name(host, _path), do: sanitize_domain(host)

  # A path-scoped host rule is `Host && PathPrefix` — the same shape (and the same
  # length-based priority win over a bare `Host`) an extra path route relies on.
  defp additional_rule(host, path) when is_binary(path) and path not in ["", "/"] do
    "Host(`#{host}`) && PathPrefix(`#{path}`)"
  end

  defp additional_rule(host, _path), do: "Host(`#{host}`)"

  # A router name is part of a label KEY, so it has to be a plain token: "/app" ->
  # "app", "/apps/events" -> "apps-events".
  defp sanitize_path(path) do
    path
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  # Websockets need no Traefik label — the HTTP upgrade is proxied transparently.
  # What DOES break them is load balancing: with more than one replica Traefik
  # round-robins, so a websocket (or LiveView) reconnect can land on a different
  # container than the one holding the session. A sticky cookie pins a client to the
  # replica it first reached.
  @doc """
  Routers + services for a deployment's `tcp_routes` — a hostname that reaches a container
  port over raw TCP instead of HTTP.

  This is the only way to reach a database by name. Every other router this module emits
  is an HTTP router, which parses what arrives as a request; a Postgres client's startup
  packet is not one, so an HTTP route in front of a database drops the connection and no
  `backend_scheme` value changes that. A TCP router matches on the TLS SNI name and
  forwards bytes.

  Three things make that work, and all three are load-bearing:

    * **The client must speak TLS.** SNI is the only thing a TCP router can match on, and
      it exists only inside a TLS handshake. `sslmode=disable` sends none, matches no TCP
      router, falls through to the HTTP routers on the same entrypoint and fails with
      `expected authentication request from server, but received H` — the `H` being the
      first byte of `HTTP/1.1`. So: `sslmode=require` at minimum.

    * **Postgres negotiates TLS in its own protocol**, not by opening with a handshake.
      Traefik reads the `SSLRequest` message, answers it, and only then muxes on the SNI
      name from the handshake that follows. This is Postgres-specific: another protocol
      is routable here only if its client opens with a real TLS `ClientHello`.

    * **The TLS options must name the `postgresql` ALPN protocol**, which is why every
      router here carries `Infrastructure.postgres_tls_options/0`. Without it the
      handshake is rejected before any of the above happens — see that function.

  Traefik terminates TLS and forwards PLAINTEXT to the container, so the certificate a
  client verifies is the proxy's, and the container sees Traefik's address as the peer on
  every connection. A `pg_hba.conf` that distinguishes clients by host no longer can.

  `entrypoints` is emitted always. A TCP router without it binds to EVERY entrypoint,
  which for a `HostSNI` rule means quietly claiming that hostname on port 80 as well.
  """
  def tcp_route_labels(deployment, routing_network) do
    case tcp_routes(deployment) do
      [] ->
        %{}

      routes ->
        exposure = to_string(Access.effective_exposure(deployment))

        base = %{
          "traefik.enable" => "true",
          network_label_key() => routing_network
        }

        Enum.reduce(routes, base, fn route, acc ->
          Map.merge(acc, one_tcp_route_labels(route, exposure))
        end)
    end
  end

  @doc """
  The Traefik router/service name of each TCP route this deployment's labels define, with
  the host it matches and whether it takes connections from some addresses only. `[]` when
  `tcp_route_labels/2` emits none. The TCP half of `route_names/1`.
  """
  @spec tcp_route_names(Deployment.t()) :: [
          %{name: String.t(), host: String.t(), restricted?: boolean()}
        ]
  def tcp_route_names(%Deployment{} = deployment) do
    for %{"host" => host, "port" => port} = route <- tcp_routes(deployment) do
      %{
        name: tcp_router_name(host, port),
        host: host,
        restricted?: route["source_range"] not in [nil, ""]
      }
    end
  end

  defp one_tcp_route_labels(route, exposure) do
    host = route["host"]
    port = route["port"]
    name = tcp_router_name(host, port)

    %{
      "traefik.tcp.routers.#{name}.rule" => "HostSNI(`#{host}`)",
      "traefik.tcp.routers.#{name}.entrypoints" => "websecure",
      "traefik.tcp.routers.#{name}.tls" => "true",
      "traefik.tcp.routers.#{name}.tls.options" => Homelab.Infrastructure.postgres_tls_options(),
      "traefik.tcp.routers.#{name}.service" => name,
      "traefik.tcp.services.#{name}.loadbalancer.server.port" => to_string(port)
    }
    |> Map.merge(wildcard_cert_labels("tcp", name, host))
    |> Map.merge(tcp_allowlist_labels(name, route, exposure))
  end

  # The port is part of the name, so one host published on two ports is two routers rather
  # than one silently overwriting the other in the label map — the same reason
  # `additional_router_name/2` folds in the path.
  defp tcp_router_name(host, port), do: "#{sanitize_domain(host)}-#{port}"

  # The firewall in front of a TCP route: only these source addresses may open a
  # connection, enforced by Traefik before it dials the backend.
  #
  # Emitted on ANY exposure, not only `:private`. The exposure modes describe how the
  # HTTP side is guarded, and a datastore is typically `:service` — it has no HTTP route
  # to protect at all — so gating this on `:private` would silently drop a range the
  # operator typed and leave the database open. `:private` is where a range is
  # *mandatory* (`Deployment.validate_private_source_ranges/2`); everywhere else it is
  # optional and honoured when present.
  #
  # TCP middlewares are a much smaller set than HTTP's: `ipAllowList` and `inFlightConn`,
  # and no forwardAuth. So `:sso_protected` has no representation here at all, which is
  # why `tcp_routes/1` refuses to emit for it rather than emitting something weaker.
  #
  # The range is never defaulted. The HTTP path falls back to the RFC1918 blocks, and
  # that fallback is wrong here: `172.16/12` covers Docker's own bridge networks, so it
  # would admit every container on this host, and a host-local connection arriving
  # through the userland proxy presents as the bridge gateway rather than its real
  # origin. A LAN client's address IS preserved — Docker's MASQUERADE rules only SNAT
  # traffic leaving containers, never inbound — so an explicit range does what it says.
  # There is no forwarded header to look past either way: `ipAllowList` sees the
  # connecting socket and nothing else.
  defp tcp_allowlist_labels(name, route, _exposure) do
    case route["source_range"] do
      range when is_binary(range) and range != "" ->
        %{
          "traefik.tcp.middlewares.#{name}-ipallow.ipallowlist.sourcerange" => range,
          "traefik.tcp.routers.#{name}.middlewares" => "#{name}-ipallow"
        }

      _ ->
        %{}
    end
  end

  defp sticky_labels(router, deployment) do
    if sticky?(deployment) do
      %{
        "traefik.http.services.#{router}.loadbalancer.sticky.cookie" => "true",
        "traefik.http.services.#{router}.loadbalancer.sticky.cookie.name" => "homelab_#{router}",
        # The session cookie rides the same HTTPS the router already enforces.
        "traefik.http.services.#{router}.loadbalancer.sticky.cookie.secure" => "true",
        "traefik.http.services.#{router}.loadbalancer.sticky.cookie.httponly" => "true"
      }
    else
      %{}
    end
  end

  defp sticky?(%{proxy_options: %{"sticky" => true}}), do: true
  defp sticky?(_deployment), do: false

  # Keyed off the ORCHESTRATOR, not the daemon: Traefik runs both providers on a
  # swarm-enabled daemon, and what decides which one discovers this workload is
  # whether we deploy it as a Swarm service or as a plain container.
  defp network_label_key, do: "traefik.#{traefik_provider()}.network"

  @doc """
  The Traefik provider that discovers what this HIAB deploys. Traefik qualifies the names
  in `route_names/1` with it: `myapp@docker`.
  """
  @spec traefik_provider() :: String.t()
  def traefik_provider do
    case Homelab.Config.orchestrator() do
      Homelab.Orchestrators.DockerSwarm -> "swarm"
      _ -> "docker"
    end
  end

  # The DEFINITIONS plus the base router's reference to them. Definitions are emitted
  # once per workload and named after the base router; every other router the workload
  # emits points at these same names (see `router_middleware_labels/3`). One definition
  # rather than one per router because the forwardAuth address is configuration — N
  # copies of it is N places to drift, and Traefik resolves a middleware name within the
  # provider namespace, so a sibling router referencing it is not a dangling reference.
  defp exposure_middleware_labels(router, exposure) do
    router
    |> exposure_middleware_definitions(exposure)
    |> Map.merge(router_middleware_labels(router, router, exposure))
  end

  # `.middlewares` for ONE router, naming the definitions owned by `owner`. Traefik reads
  # the value as a comma-joined LIST, so it is built by joining names: anything that later
  # needs a second middleware on the same router must EXTEND this list. Assigning the key
  # a bare string elsewhere would silently drop the exposure guard.
  defp router_middleware_labels(router, owner, exposure) do
    case exposure_middleware_names(owner, exposure) do
      [] -> %{}
      names -> %{"traefik.http.routers.#{router}.middlewares" => Enum.join(names, ",")}
    end
  end

  defp exposure_middleware_names(owner, "sso_protected"), do: ["#{owner}-auth"]
  defp exposure_middleware_names(owner, "private"), do: ["#{owner}-ipallow"]
  defp exposure_middleware_names(_owner, "service"), do: []
  defp exposure_middleware_names(_owner, _public), do: []

  defp exposure_middleware_definitions(router, "sso_protected") do
    %{
      "traefik.http.middlewares.#{router}-auth.forwardauth.address" =>
        Homelab.Config.forward_auth_address(),
      "traefik.http.middlewares.#{router}-auth.forwardauth.trustForwardHeader" => "true",
      "traefik.http.middlewares.#{router}-auth.forwardauth.authResponseHeaders" =>
        "X-authentik-username,X-authentik-groups,X-authentik-email"
    }
  end

  defp exposure_middleware_definitions(router, "private") do
    %{
      "traefik.http.middlewares.#{router}-ipallow.ipallowlist.sourcerange" =>
        "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
    }
  end

  defp exposure_middleware_definitions(_router, "service"), do: %{}

  defp exposure_middleware_definitions(_router, _public), do: %{}

  @doc """
  The apps a workload whose labels are `labels` would serve with less protection than
  their access mode asks for, of `deployment` and the deployments in its network
  namespace, whose routes it carries. A deployment that is to leave the namespace is in it
  until its container is replaced (`Netns.not_left_yet/1`).

  Every router of an app has to go through the forward-auth check for `:sso_protected`
  and through the IP allowlist for `:private`. An app that is not to be proxied may have
  no router at all.

  A container keeps the labels it was created with. When the access mode was changed and
  no deploy has applied it, the container runs on with the guard of the previous mode, or
  none. The routers it has for an app are the ones labelled as that deployment's, whatever
  name, path and port they have. Those of a deployment that was deleted, or whose container
  is not in the namespace any more, are nobody's: nothing listens there. A container created
  before routers had that label is read as `routers_before_owners/4` says.

  An app with no container is not served, so it lacks nothing.
  """
  @spec unguarded_apps(Deployment.t(), map()) :: [Deployment.t()]
  def unguarded_apps(%Deployment{} = deployment, labels),
    do: for({app, _routers} <- unguarded_routes(deployment, labels), do: app)

  @typedoc """
  An HTTP router a workload's labels define: what it matches and how it ranks among others
  that do, where it listens, what it sends to and through, and the id of the deployment it is
  for, nil on a container from before that was written. `guards` are the checks among its
  middlewares.
  """
  @type router :: %{
          name: String.t(),
          rule: String.t(),
          priority: pos_integer(),
          entry_points: [String.t()],
          tls?: boolean(),
          owner: String.t() | nil,
          service: String.t(),
          port: String.t() | nil,
          middlewares: [String.t()],
          guards: [:sso_protected | :private]
        }

  @doc """
  `unguarded_apps/2`, each app with the routers that lead to it without its check.

  Those are the routers of the app. On a container from before routers said whose they are
  they are all of its routers: one that HIAB cannot tell may be the app's too, and a container
  that lacks a check for one app is taken off Traefik for every app in it.
  """
  @spec unguarded_routes(Deployment.t(), map()) :: [{Deployment.t(), [router()]}]
  def unguarded_routes(%Deployment{} = deployment, labels) do
    routers = http_routers(labels)
    labelled? = labelled?(routers)

    for {app, own} <- own_routes(deployment, labels, routers),
        unguarded?(Access.effective_exposure(app), own),
        do: {app, if(labelled?, do: own, else: routers)}
  end

  @doc """
  The routers a workload whose labels are `labels` has for each app it serves, of
  `deployment` and those in its network namespace (`unguarded_apps/2`).
  """
  @spec own_routes(Deployment.t(), map()) :: [{Deployment.t(), [router()]}]
  def own_routes(%Deployment{} = deployment, labels),
    do: own_routes(deployment, labels, http_routers(labels))

  defp own_routes(deployment, labels, routers) do
    children = Netns.children(deployment) ++ Netns.not_left_yet(deployment)
    labelled? = labelled?(routers)

    for %{external_id: container} = app when is_binary(container) <- [deployment | children] do
      own =
        if labelled?,
          do: Enum.filter(routers, &(&1.owner == to_string(app.id))),
          else: routers_before_owners(app, routers, labels, [deployment | children] -- [app])

      {app, own}
    end
  end

  defp labelled?(routers), do: Enum.any?(routers, & &1.owner)

  @doc "Whether a workload whose labels are `labels` has an HTTP route, whoever it is for."
  @spec carries_http_routes?(map()) :: boolean()
  def carries_http_routes?(labels), do: http_routers(labels) != []

  defp unguarded?(:public, _routers), do: false

  defp unguarded?(guard, routers) when guard in [:sso_protected, :private],
    do: Enum.any?(routers, &(guard not in &1.guards))

  defp unguarded?(_not_proxied, routers), do: routers != []

  # The routers of `app` on a container whose routers do not say whose they are.
  #
  # A container that serves this app alone may have served others that have left its
  # namespace since. What tells is the access mode the app had when the container was
  # created, which has always been a label. Every router of a guarded app had its guard,
  # except that v0.0.24 to v0.0.34 left it out for a path: such a router counts when it is for
  # a host that the app has a guarded one for, or the app has it still.
  defp routers_before_owners(app, routers, labels, []) do
    case labels["homelab.exposure"] do
      "public" ->
        routers

      mode when mode in ["sso_protected", "private"] ->
        guard = String.to_existing_atom(mode)
        hosts = for router <- routers, guard in router.guards, do: host_rule(router)
        Enum.filter(routers, &(host_rule(&1) in hosts)) ++ current_routers(app, routers)

      _not_proxied ->
        []
    end
  end

  # On a shared one, an app that is guarded must not be taken off for a router that may be
  # another's, so only those count that the app has exactly so now. One that is not to be
  # proxied has none now: those count that it had with the domain it still has, unless
  # another app has them.
  defp routers_before_owners(app, routers, _labels, others) do
    if Access.proxy_mode?(app) do
      current_routers(app, routers)
    else
      current_routers(%{app | exposure_mode_override: "public"}, routers) --
        Enum.flat_map(others, &current_routers(&1, routers))
    end
  end

  defp current_routers(app, routers) do
    now = for router <- current_routers(app), do: {router.rule, router.port}
    Enum.filter(routers, &({&1.rule, &1.port} in now))
  end

  defp current_routers(app), do: http_routers(build_routing_labels(app, nil))

  @doc """
  The rules of the HTTP routers that the settings of `app` give it, whatever its container
  has.
  """
  @spec current_rules(Deployment.t()) :: [String.t()]
  def current_rules(%Deployment{} = app), do: Enum.map(current_routers(app), & &1.rule)

  @doc """
  The rule for the whole host of a router HIAB wrote, which is that of the router unless it
  is for a path: the path comes after the host.
  """
  @spec host_rule(router()) :: String.t()
  def host_rule(router), do: router.rule |> String.split(" && ") |> hd()

  @doc """
  The HTTP routers `labels` define, read as Traefik reads them: a container that HIAB did
  not make can have them in any case, with blanks in a list, and with TLS switched on by any
  of its options.

  Releases before v0.0.24 wrote no `.service`. Traefik then takes the workload's only
  service.
  """
  @spec http_routers(map()) :: [router()]
  def http_routers(labels) do
    traefik =
      for {"traefik." <> _ = key, value} <- labels,
          into: %{},
          do: {String.downcase(key), value}

    only_service = only_service(labels)

    for {key, rule} <- labels, name <- router_named(key) do
      router = "traefik.http.routers.#{String.downcase(name)}."
      service = traefik[router <> "service"] || only_service || name
      middlewares = list_label(traefik, router <> "middlewares")

      %{
        name: name,
        rule: rule,
        priority: priority(traefik[router <> "priority"], rule),
        entry_points: list_label(traefik, router <> "entrypoints"),
        tls?: tls?(traefik, router <> "tls"),
        owner: labels[@router_owner <> name],
        service: service,
        port:
          traefik["traefik.http.services.#{String.downcase(service)}.loadbalancer.server.port"],
        middlewares: middlewares,
        guards: Enum.flat_map(middlewares, &guards(traefik, &1))
      }
    end
  end

  # The router whose rule the label `key` is, if it is one.
  defp router_named(key) do
    with ["traefik", http, routers, name, rule] <- String.split(key, "."),
         ["http", "routers", "rule"] <- Enum.map([http, routers, rule], &String.downcase/1) do
      [name]
    else
      _another_label -> []
    end
  end

  # The name of the one service `labels` define, nil when they define none or several.
  defp only_service(labels) do
    names =
      for {key, _value} <- labels,
          ["traefik", http, services, name | _option] <- [String.split(key, ".")],
          String.downcase(http) == "http" and String.downcase(services) == "services",
          do: name

    case Enum.uniq_by(names, &String.downcase/1) do
      [name] -> name
      _none_or_several -> nil
    end
  end

  # The values Go takes for true.
  defp tls?(traefik, key) do
    case traefik[key] do
      nil -> Enum.any?(traefik, fn {other, _value} -> String.starts_with?(other, key <> ".") end)
      value -> value in ~w(1 t T TRUE true True)
    end
  end

  # HIAB writes none, and a container of someone else can have one. Traefik takes 0, as it
  # takes none, for the length of the rule.
  defp priority(text, rule) do
    case Integer.parse(text || "") do
      {priority, ""} when priority != 0 -> priority
      _none -> byte_size(rule)
    end
  end

  defp list_label(traefik, key) do
    for item <- String.split(traefik[key] || "", ","),
        item = String.trim(item),
        item != "",
        do: item
  end

  defp guards(traefik, middleware) do
    middleware = String.downcase(middleware)

    for {guard, option} <- [
          sso_protected: "forwardauth.address",
          private: "ipallowlist.sourcerange"
        ],
        Map.has_key?(traefik, "traefik.http.middlewares.#{middleware}.#{option}"),
        do: guard
  end

  @doc """
  Which protocol Traefik speaks to this deployment's containers: `"http"` or `"https"`.

  Plaintext is the default and the overwhelming majority — a containerised app usually
  lets the proxy in front of it terminate TLS. Some do not: code-server, a Unifi
  controller and anything started with a `--cert` flag serve TLS on their own port and
  answer a plaintext request with `400 Bad Request`. That 400 is the whole reason this
  setting exists, and it is unreadable from the outside — the route is up, the port is
  right, the container is healthy, and the browser gets a 400 with no explanation.

  A DECISION, like `routed_port/1`, never a guess. A backend's protocol cannot be
  inferred from its port (8443 is a convention, not a promise) and probing it at deploy
  time would answer for the container running now rather than the one the spec builds.
  """
  @spec backend_scheme(Deployment.t()) :: String.t()
  def backend_scheme(%Deployment{proxy_options: %{"backend_scheme" => "https"}}), do: "https"
  def backend_scheme(_deployment), do: "http"

  # Everything a router's SERVICE needs to reach the container: the port, and — only when
  # the backend speaks TLS — the scheme and the transport that makes it work.
  #
  # One function, called by all three of the places that emit a service, because a
  # deployment whose base route reaches an HTTPS backend has no route that reaches a
  # plaintext one: it is one container, and the extra paths and host aliases land on the
  # same server. Splitting the scheme across the three emitters is how the base route
  # ends up fixed and the websocket path left answering 400.
  #
  # `scheme` is omitted rather than written as `http` when it is plaintext, so an
  # existing deployment's labels do not all change the first time this ships — a label
  # diff is what decides whether a container gets recreated.
  defp backend_labels(service, port, "https") do
    %{
      "traefik.http.services.#{service}.loadbalancer.server.port" => port,
      "traefik.http.services.#{service}.loadbalancer.server.scheme" => "https",
      # Without this the 400 becomes a 500: the backend's certificate is self-signed and
      # names something other than the container Traefik dialled. See
      # `Homelab.Infrastructure.ensure_internal_tls_transport/0` for why there is nothing
      # to verify on this hop.
      "traefik.http.services.#{service}.loadbalancer.serverstransport" =>
        Homelab.Infrastructure.internal_tls_transport()
    }
  end

  defp backend_labels(service, port, _http) do
    %{"traefik.http.services.#{service}.loadbalancer.server.port" => port}
  end

  @doc """
  The container port the proxy forwards to, and the port an HTTP healthcheck probes.

  An explicit `routed_port` is a DECISION and always wins. Everything below it is a
  guess, kept only for deployments that never made one.

  The guess is why example.org served a 502: `PortRoles.infer/1` calls *every*
  conventional HTTP port "web" (8000 and 8080 are both on the list), so an app
  exposing two of them had its upstream decided by array order — and an operator's
  explicit pick was re-inferred back to "web" on the next save, handing the route to
  whichever port happened to come first. Traefik pointed at a port nothing listened
  on. `role` is a hint about what a port *is*; it must not decide where traffic goes.
  """
  def routed_port(%Deployment{routed_port: port}) when is_integer(port), do: to_string(port)
  def routed_port(%Deployment{} = deployment), do: guess_port(Access.effective_ports(deployment))

  @doc """
  The port `routed_port/1` falls back to when a deployment recorded no decision.

  UDP ports are excluded from the guess entirely, never merely deprioritized. This picks
  an HTTP backend for Traefik, and Traefik's http services speak TCP only — a UDP port is
  not a worse candidate than a TCP one, it is not a candidate. A game server publishing
  27900/udp alongside a TCP admin port must never have its route handed to the UDP port
  just because it came first in the array.

  Public for the deploy wizard, which has a list of port maps and no Deployment yet, and
  must grey out the same port this would route to. A second copy of the rule there is how
  the wizard ends up guarding a different port than the spec builder routes to.
  """
  def guess_port(ports) when is_list(ports) do
    routable = Enum.reject(ports, &Access.udp?/1)

    port =
      Enum.find(routable, fn p -> p["role"] == "web" end) ||
        Enum.find(routable, fn p -> !p["optional"] end) ||
        List.first(routable)

    case port do
      nil -> "80"
      p -> to_string(p["internal"] || p["container_port"] || "80")
    end
  end

  defp sanitize_domain(domain) do
    domain
    |> String.downcase()
    |> String.replace(".", "-")
    |> String.replace(~r/[^a-z0-9-]/, "")
  end

  defp memory_limit_bytes(limits) do
    mb = get_in(limits || %{}, ["memory_mb"]) || 256
    mb * 1_048_576
  end

  defp cpu_limit_nanocpus(limits) do
    shares = get_in(limits || %{}, ["cpu_shares"]) || 512
    shares * 1_000_000
  end
end
