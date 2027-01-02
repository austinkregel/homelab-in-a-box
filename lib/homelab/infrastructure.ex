defmodule Homelab.Infrastructure do
  @moduledoc """
  Manages system-level infrastructure services (reverse proxy, DNS, auth providers).
  These are deployed as regular containers but tagged as system services.
  """

  require Logger
  alias Homelab.Deployments
  alias Homelab.Deployments.Netns
  alias Homelab.Deployments.RouteNetwork
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Docker.Client
  alias Homelab.Docker.ContainerReplace
  alias Homelab.Docker.Network
  alias Homelab.Infrastructure.CertResolver
  alias Homelab.Infrastructure.ClosedRoutes
  alias Homelab.Infrastructure.DialledApps
  alias Homelab.Networking.DnsReadiness
  alias Homelab.Networking.Hostname
  alias Homelab.Observability.Stacks
  alias Homelab.Services.ActivityLog

  @system_label "homelab.system"
  # The plane's own backbone: HIAB, its two Postgres servers, the registries and Traefik.
  # No app joins it; an app and Traefik meet on the app's own route network
  # (`Homelab.Deployments.RouteNetwork`). Namespaced `homelab-iab-` so it never collides
  # with an existing stack's `homelab-internal`.
  @network "homelab-iab-internal"

  @traefik "homelab-traefik"

  # The catch-all router, its errors middleware and its service all carry this one name.
  # Traefik namespaces the three separately, so one name is not a collision; it is what
  # makes the `hiab-hold@file` reference in the static config below read unambiguously.
  @hold_router "hiab-hold"

  # Where Traefik keeps the `letsencrypt` resolver's account and certificates, inside its
  # container (the `homelab-traefik-certs` volume is mounted at /letsencrypt).
  @acme_storage "/letsencrypt/acme.json"

  @system_templates %{
    "traefik" => %{
      name: "Traefik",
      image: "traefik:v3.6",
      # Only the public web entrypoints are bound to the host. Traefik's API and
      # dashboard stay on :8080 *inside* the container (reached over the Docker
      # network as homelab-traefik:8080 for metrics/API) and are deliberately NOT
      # host-exposed — that insecure dashboard must never be reachable externally,
      # and host-binding it also collided with app deployments' own ports.
      ports: [
        %{"host" => 80, "container" => 80},
        %{"host" => 443, "container" => 443}
      ],
      volumes: [
        %{
          "source" => "/var/run/docker.sock",
          "target" => "/var/run/docker.sock",
          "type" => "bind"
        },
        %{
          "source" => "homelab-traefik-certs",
          "target" => "/letsencrypt",
          "type" => "volume"
        },
        # Dynamic-config drop dir. The app writes its OWN ingress route here at
        # runtime (see `ensure_self_ingress/0`) instead of it being declared as
        # static container labels — HIAB automates route management, it isn't a
        # compose file.
        %{
          "source" => "homelab-traefik-dynamic",
          "target" => "/dynamic",
          "type" => "volume"
        }
      ],
      command: [
        "--api.insecure=true",
        # INFO so ACME/cert activity is actually observable in `docker logs`
        # (Traefik defaults to ERROR, which silently hides successful DNS-01 steps).
        "--log.level=INFO",
        "--providers.docker=true",
        "--providers.docker.exposedbydefault=false",
        # The network Traefik resolves a backend address on when a container's own
        # `traefik.docker.network` label names one it is not attached to. With no
        # default the provider takes the first network on the container — for a
        # deployment that is its tenant network, which Traefik has no interface on,
        # so the route resolves to an address it cannot reach and the app answers
        # 504 while looking healthy. Naming it here makes the fallback the routing
        # fabric instead of whichever network happens to sort first.
        "--providers.docker.network=#{@network}",
        # File provider for app-written dynamic config (the self ingress route).
        "--providers.file.directory=/dynamic",
        "--providers.file.watch=true",
        "--entryPoints.web.address=:80",
        "--entryPoints.websecure.address=:443",
        # The HTTP->HTTPS redirect is NOT here. It is appended by
        # `build_traefik_template/0` once a real certificate has been observed —
        # see `tls_enforced?/0`. Redirecting before then sends every visitor to an
        # entrypoint serving Traefik's built-in self-signed default, which browsers
        # refuse, so a box whose domain is still propagating is unreachable rather
        # than merely unencrypted.
        #
        # Every router on the public entrypoint inherits the hold page's `errors`
        # middleware, which is what covers the window a router-level trick cannot see:
        # the container is up, so its labels exist and its route is live, but nothing is
        # listening on the routed port yet and Traefik answers 502. Attached here rather
        # than as a label per deployment so it also covers workloads that are ALREADY
        # running -- a label only reaches a container that is created again.
        #
        # It names a middleware from the file provider, and Traefik disables a router
        # whose middleware does not resolve. So `ensure_traefik/0` writes `hold.yml`
        # before it can recreate the proxy, and again after: the only moment the name is
        # unresolvable is a fresh install between Traefik's first start and that write,
        # when there are no app routers to disable yet.
        "--entryPoints.websecure.http.middlewares=#{@hold_router}@file",
        # No certificate resolver here. `build_traefik_template/0` appends the whole
        # `letsencrypt` resolver (storage, email, DNS-01 challenge) once `acme_ready?/0`
        # holds; see `acme_cmd/1` for why it is all or nothing.
        "--metrics.prometheus=true",
        "--metrics.prometheus.addRoutersLabels=true",
        "--metrics.prometheus.addServicesLabels=true"
      ],
      labels: %{
        @system_label => "true",
        "homelab.system.role" => "reverse-proxy"
      }
    },
    "pihole" => %{
      name: "Pi-hole",
      image: "pihole/pihole:latest",
      env: ["TZ=UTC"],
      # 53 is published TWICE, once per transport. Resolvers send queries over UDP and
      # fall back to TCP only for truncated/zone-transfer traffic, so the tcp-only
      # binding this used to get meant Pi-hole answered essentially nothing while
      # looking correctly provisioned.
      ports: [
        %{"host" => 53, "container" => 53, "protocol" => "udp"},
        %{"host" => 53, "container" => 53, "protocol" => "tcp"},
        %{"host" => 8053, "container" => 80}
      ],
      volumes: [
        %{"source" => "homelab-pihole-etc", "target" => "/etc/pihole", "type" => "volume"},
        %{"source" => "homelab-pihole-dns", "target" => "/etc/dnsmasq.d", "type" => "volume"}
      ],
      command: [],
      labels: %{
        @system_label => "true",
        "homelab.system.role" => "dns"
      }
    }
  }

  @doc """
  True when the PLANE ITSELF is running inside a container.

  Not a fact about the daemon (`DaemonFacts` reads `/info`, which describes the
  host either way) — a fact about us, and the difference decides whether a
  `System.user_home()`-derived default is a path the operator chose or a path
  inside a container that vanishes with it. Prod is exactly this shape: one
  self-provisioning container on the host, `HOME=/root`.

  Two signals, both of which this codebase already relies on elsewhere:

    * `/.dockerenv` — the daemon creates it in every container it starts.
    * `$HOSTNAME` shaped like a container id — the same probe
      `Homelab.SelfContainer.id/0` and `Infrastructure.self_service_url/0`
      use to find our own container through the Engine API.

  Overridable with `config :homelab, :containerized, true | false` so a test (or
  an unusual install) can state the answer instead of inferring it.
  """
  def containerized? do
    case Application.get_env(:homelab, :containerized) do
      flag when is_boolean(flag) -> flag
      _ -> File.exists?("/.dockerenv") or hostname_is_container_id?()
    end
  end

  defp hostname_is_container_id? do
    Homelab.ContainerId.hostname?(System.get_env("HOSTNAME"))
  end

  @doc "The shared internal Docker network all system services sit on."
  def internal_network, do: @network

  @doc "The name of the container HIAB runs Traefik in."
  def traefik_container, do: @traefik

  @doc "The label marking a container as a homelab system service."
  def system_label, do: @system_label

  @doc "Idempotently ensures the shared internal network exists."
  def ensure_internal_network, do: ensure_network(@network)

  def list_system_services do
    case Client.get(
           "/containers/json?all=true&filters=#{URI.encode_www_form(Jason.encode!(%{"label" => ["#{@system_label}=true"]}))}"
         ) do
      {:ok, containers} when is_list(containers) ->
        {:ok,
         Enum.map(containers, fn c ->
           %{
             id: c["Id"],
             name: c["Names"] |> List.first() |> String.trim_leading("/"),
             image: c["Image"],
             status: c["State"],
             role: get_in(c, ["Labels", "homelab.system.role"]) || "unknown"
           }
         end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Idempotently ensures Traefik is running. Returns `{:ok, :already_running}`
  or `{:ok, :started}` on success.

  A running Traefik that could not be moved onto or off a tenant network, or a running
  routed deployment that could not join the ingress network, returns
  `sync_traefik_networks/0`'s error instead: the proxy is up, but those routes are not
  served as configured.
  """
  def ensure_traefik do
    with {:ok, template} <- build_traefik_template(),
         :ok <- ensure_network(@network),
         # BEFORE the proxy can be recreated, not only after. The template's entrypoint
         # middleware names `hiab-hold@file`, and a Traefik that comes up with that name
         # unresolvable disables every router that inherits it -- i.e. all of them. This
         # write is what guarantees the file is already in the (persistent) dynamic
         # volume when the new container reads it. On a fresh install it instead fails
         # and logs -- there is no container to write into yet -- which is also the one
         # case where no app router exists to be disabled, and the write below covers.
         _ <- ensure_hold_ingress(),
         # Same ordering, same reason: a service naming a serversTransport that does not
         # resolve is an errored service, and the deployments that name it are exactly
         # the ones whose backends speak TLS. Written before the proxy can come up so
         # the name is already in the dynamic volume, and again below for the fresh
         # install where there was no container to write into yet.
         _ <- ensure_internal_tls_transport(),
         # Same ordering, same reason again: a Postgres TCP router naming TLS options
         # that do not resolve cannot complete a handshake, and the failure surfaces to
         # whoever is holding a psql prompt rather than to this process.
         _ <- ensure_postgres_tls_options(),
         # Before a new container routes the app whose path this refuses.
         _ <- ensure_private_forward_auth_path(),
         result when result in [{:ok, :already_running}, {:ok, :started}] <-
           ensure_traefik_current(template) do
      synced = sync_traefik_networks()
      # Register the plane's OWN route + wildcard cert with the proxy it just
      # ensured. Best-effort: a failure here shouldn't fail the whole ensure.
      _ = ensure_self_ingress()
      # The fresh-install path, where the write above had no container to reach.
      _ = ensure_hold_ingress()
      _ = ensure_internal_tls_transport()
      _ = ensure_postgres_tls_options()
      _ = ensure_private_forward_auth_path()

      case synced do
        :ok -> result
        {:error, _} = error -> error
      end
    end
  end

  @self_ingress_router "homelab"
  # YAML, not JSON: Traefik's file provider parses .yml/.yaml/.toml and SILENTLY
  # ignores .json — so a JSON route file loads no router, and Traefik never
  # requests a cert (no error, empty acme.json).
  @self_ingress_file "homelab.yml"
  @traefik_dynamic_dir "/dynamic"

  @doc """
  Registers the homelab UI's own ingress with the running Traefik.

  The plane can't put Traefik labels on its OWN already-running container, so it
  routes to itself via Traefik's file provider instead: it writes a dynamic-config
  file into the proxy's `/dynamic` dir defining a router for `Host(base_domain)`
  that requests the wildcard cert (`main` + `*.base_domain`) — so `*.<domain>` is
  provisioned up front — and a service pointing back at this container over the
  internal network. Idempotent (same file each time) and best-effort.
  """
  def ensure_self_ingress do
    base = Homelab.Config.base_domain()
    url = self_service_url()

    if is_nil(url) do
      Logger.warning(
        "Infrastructure: no own service URL — $HOSTNAME is unset or does not name a " <>
          "container this daemon knows, and :self_service_url is not configured; " <>
          "skipping self-ingress"
      )

      :ok
    else
      case put_dynamic_config(@self_ingress_file, self_ingress_yaml(base, url)) do
        :unchanged ->
          :ok

        :ok ->
          Logger.info("Infrastructure: registered self-ingress #{base} -> #{url}")
          :ok

        {:error, reason} ->
          Logger.warning("Infrastructure: self-ingress upload failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  @doc """
  Traefik dynamic-config (YAML) for the homelab's own route. Built as explicit lines
  (not a heredoc) to keep indentation exact, and every dynamic value is double-quoted —
  `*.<domain>` in particular MUST be quoted or YAML reads the leading `*` as an alias.

  Rendered from two decisions:

    * the plain router while HTTPS is not enforced (`tls_enforced?/0`);
    * the TLS router while ACME is ready (`acme_ready?/0`) or HTTPS is enforced, naming
      the resolver `Homelab.Infrastructure.CertResolver.resolver/1` gives for
      `acme_ready?/0`'s answer.

  ## Options

    * `:acme_ready?` — `acme_ready?/0`'s answer, so it is not asked.
    * `:tls_enforced?` — `tls_enforced?/0`'s answer, so it is not asked.

  Unknown options raise.
  """
  def self_ingress_yaml(base_domain, service_url, opts \\ []) do
    opts = Keyword.validate!(opts, [:acme_ready?, :tls_enforced?])
    r = @self_ingress_router
    enforced? = Keyword.get_lazy(opts, :tls_enforced?, &tls_enforced?/0)
    ready? = Keyword.get_lazy(opts, :acme_ready?, &acme_ready?/0)

    Enum.join(
      ["http:", "  routers:"] ++
        plain_router(r, base_domain, not enforced?) ++
        tls_router(r, base_domain, ready? or enforced?, CertResolver.resolver(ready?)) ++
        [
          "  services:",
          "    #{r}:",
          "      loadBalancer:",
          "        servers:",
          "          - url: \"#{service_url}\""
        ],
      "\n"
    ) <> "\n"
  end

  # A router carrying `tls` is matched on TLS connections ONLY, so one router listed on
  # both entrypoints cannot serve plain HTTP as well — it takes two. This is the one
  # that makes the control plane reachable before a certificate exists, which is the
  # whole point of not redirecting yet.
  #
  # It is dropped once the redirect latches on. That is belt-and-braces rather than
  # load-bearing: entrypoint-level redirection happens before router matching, so it
  # would already be unreachable. Leaving an HTTP route to the control plane defined
  # when nothing can reach it is the kind of thing that is true until someone changes
  # the entrypoint.
  defp plain_router(_r, _base_domain, false), do: []

  defp plain_router(r, base_domain, true) do
    [
      "    #{r}-http:",
      "      rule: \"Host(`#{base_domain}`)\"",
      "      entryPoints:",
      "        - web",
      "      service: #{r}"
    ]
  end

  # Asks for the wildcard (`main` + `*.base_domain`) so every deployment beneath the
  # base domain is covered by the one certificate.
  #
  # Rendered while ACME is ready or HTTPS is enforced (`self_ingress_yaml/3`). While ACME
  # is held back the static config defines no `letsencrypt` resolver (`acme_cmd/1`), and
  # Traefik does not disable a router naming a resolver it does not have: it serves the
  # router with whatever certificate its store picks, the self-signed default when it
  # holds none, and logs "Router uses a nonexistent certificate resolver" on every
  # configuration reload (`cmd/traefik/traefik.go`, v3.6.25). So it is left out while held
  # back, where the plain router serves the plane, and kept once HTTPS is enforced, where
  # the plain router is gone and this is the plane's only route. Kept that way, it names
  # `resolver`, which is `nil` while ACME is held back: Traefik then serves it with the
  # certificates it already holds.
  defp tls_router(_r, _base_domain, false, _resolver), do: []

  defp tls_router(r, base_domain, true, resolver) do
    [
      "    #{r}:",
      "      rule: \"Host(`#{base_domain}`)\"",
      "      entryPoints:",
      "        - websecure",
      "      service: #{r}",
      "      tls:"
    ] ++
      cert_resolver_line(resolver) ++
      [
        "        domains:",
        "          - main: \"#{base_domain}\"",
        "            sans:",
        "              - \"*.#{base_domain}\""
      ]
  end

  defp cert_resolver_line(nil), do: []
  defp cert_resolver_line(resolver), do: ["        certResolver: #{resolver}"]

  # The serversTransport a route uses when its backend speaks TLS. One name, defined by
  # the file provider (like `hiab-hold`), referenced from generated Docker labels.
  @internal_tls_transport "hiab-internal-tls"
  @internal_tls_file "internal-tls.yml"

  @doc """
  The `serversTransport` reference a TLS backend's service label must carry.

  Provider-qualified (`@file`) because that is how Traefik resolves a name defined by
  one provider from a label written by another — the same shape the entrypoint's
  `hiab-hold@file` middleware reference uses.
  """
  def internal_tls_transport, do: "#{@internal_tls_transport}@file"

  @doc """
  Registers the transport Traefik uses to reach a backend over HTTPS.

  An app that terminates TLS itself (code-server, a Unifi controller, anything shipping
  `--cert`) answers 400 to the plaintext request Traefik sends by default. Pointing the
  service at `https` fixes that and immediately hits the second half of the problem:
  the certificate is self-signed and issued for something other than the container name
  Traefik dials, so verification fails and the 400 becomes a 500.

  Verification is therefore off on this transport. That is not a shortcut — on this hop
  there is nothing to verify. Traefik reaches the backend by container name on a private
  Docker network, and no CA issues certificates for `homelab-code-server`; a name that
  cannot be authenticated cannot be checked. What the hop still gets is encryption, and
  what protects it is the network, which is the same protection the plaintext backends
  beside it rely on entirely.

  It is a named transport rather than Traefik's global `serversTransport.insecureSkipVerify`
  for two reasons: the global form is STATIC config, so it would reach an existing install
  only by recreating the proxy, and it would silently drop verification for every future
  backend rather than the ones that asked. Idempotent (same file each time) and
  best-effort.
  """
  def ensure_internal_tls_transport do
    case put_dynamic_config(@internal_tls_file, internal_tls_yaml()) do
      written when written in [:ok, :unchanged] ->
        :ok

      {:error, reason} ->
        Logger.warning("Infrastructure: internal-TLS transport upload failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc "Pure Traefik dynamic-config (YAML) for the internal-TLS transport. Public for testing."
  def internal_tls_yaml do
    Enum.join(
      [
        "http:",
        "  serversTransports:",
        "    #{@internal_tls_transport}:",
        "      insecureSkipVerify: true"
      ],
      "\n"
    ) <> "\n"
  end

  # The TLS options a Postgres TCP router must carry. One name, defined by the file
  # provider, referenced from generated Docker labels -- the same shape as
  # `hiab-internal-tls` above.
  @postgres_tls_options "hiab-postgres"
  @postgres_tls_file "postgres-tls.yml"

  @doc """
  The `tls.options` reference a Postgres TCP router's labels must carry.

  Provider-qualified (`@file`), like `internal_tls_transport/0`.
  """
  def postgres_tls_options, do: "#{@postgres_tls_options}@file"

  @doc """
  Registers the TLS options that let a Postgres client complete a handshake with the
  proxy.

  Without this a TCP route to Postgres fails at the TLS layer, and the error names
  nothing an operator would connect to routing: `psql` reports `SSL error: tlsv1 alert
  no application protocol` and Traefik logs `client requested unsupported application
  protocols (["postgresql"])`.

  The cause is ALPN. libpq 17 advertises the `postgresql` protocol in its ClientHello,
  and the `websecure` entrypoint these routers share with every HTTP route offers only
  `h2` and `http/1.1`. A TLS server presented with an ALPN list it shares nothing with
  rejects the handshake outright rather than negotiating nothing, so the connection dies
  before Traefik's router ever sees it.

  Naming `postgresql` here is what gives the two lists an overlap. It is scoped to the
  routers that reference it, so the HTTP routers on the same entrypoint keep negotiating
  h2 exactly as before -- Traefik resolves TLS options per router, and the TCP muxer
  picks the router by SNI before the handshake begins. A client that advertises no ALPN
  at all (libpq before 17) is unaffected either way: with nothing to match, TLS simply
  skips the negotiation.

  Idempotent (same file each time) and best-effort.
  """
  def ensure_postgres_tls_options do
    case put_dynamic_config(@postgres_tls_file, postgres_tls_yaml()) do
      written when written in [:ok, :unchanged] ->
        :ok

      {:error, reason} ->
        Logger.warning("Infrastructure: Postgres TLS options upload failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc "Pure Traefik dynamic-config (YAML) for the Postgres TLS options. Public for testing."
  def postgres_tls_yaml do
    Enum.join(
      [
        "tls:",
        "  options:",
        "    #{@postgres_tls_options}:",
        "      alpnProtocols:",
        "        - postgresql"
      ],
      "\n"
    ) <> "\n"
  end

  @forward_auth_path_file "forward-auth-path.yml"
  @forward_auth_path_router "hiab-forward-auth-path"

  @doc """
  Has Traefik refuse requests to these `hosts`, and no others, for the path it asks about
  apps on SSO. Traefik itself asks inside Docker and is not refused.
  """
  @spec ensure_forward_auth_path([String.t()]) :: :ok | {:error, term()}
  def ensure_forward_auth_path(hosts) do
    case put_dynamic_config(@forward_auth_path_file, forward_auth_path_yaml(hosts)) do
      written when written in [:ok, :unchanged] ->
        :ok

      {:error, reason} ->
        Logger.warning("Infrastructure: forward-auth path upload failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Pure Traefik dynamic-config (YAML) for `ensure_forward_auth_path/1`. Public for testing.

  The rule looks for the path anywhere, as a web server may take it behind `/index.php`.
  Its priority is above any an app's own routes get, which is the length of their rule.
  """
  @spec forward_auth_path_yaml([String.t()]) :: String.t()
  def forward_auth_path_yaml([]), do: "# Nothing is refused.\n"

  def forward_auth_path_yaml(hosts) do
    r = @forward_auth_path_router
    any_host = Enum.map_join(hosts, " || ", &"Host(`#{&1}`)")

    router = fn name, entrypoint, tls ->
      [
        "    #{name}:",
        "      rule: '(#{any_host}) && PathRegexp(`(?i)outpost\\.goauthentik\\.io`)'",
        "      priority: 100000",
        "      entryPoints:",
        "        - #{entrypoint}",
        "      middlewares:",
        "        - #{r}",
        "      service: noop@internal"
      ] ++ tls
    end

    # A router with `tls` is matched on TLS connections only, so it takes two.
    Enum.join(
      ["http:", "  routers:"] ++
        router.(r, "websecure", ["      tls: {}"]) ++
        router.(r <> "-http", "web", []) ++
        [
          "  middlewares:",
          "    #{r}:",
          "      ipAllowList:",
          "        sourceRange:",
          "          - \"255.255.255.255/32\""
        ],
      "\n"
    ) <> "\n"
  end

  # Only aut.hair's path is private, and an install without one has no such file.
  defp ensure_private_forward_auth_path,
    do: Homelab.SignInProvider.keep_check_private(Homelab.SignInProvider.current())

  @hold_file "hold.yml"

  @doc """
  Registers the hold-page ingress: the routing half of the "we're deploying, try again
  in a moment" pages (`HomelabWeb.HoldPage`).

  Written to the same dynamic-config dir as the self ingress, and for the same reason —
  the plane cannot label its own running container, and neither of these routes belongs
  to a deployment. Idempotent (same file each time) and best-effort.
  """
  def ensure_hold_ingress do
    base = Homelab.Config.base_domain()
    url = self_service_url()

    if is_nil(url) do
      Logger.warning(
        "Infrastructure: no own service URL — $HOSTNAME is unset or does not name a " <>
          "container this daemon knows, and :self_service_url is not configured; " <>
          "skipping hold-page ingress"
      )

      :ok
    else
      case put_dynamic_config(@hold_file, hold_ingress_yaml(base, url)) do
        :unchanged ->
          :ok

        :ok ->
          Logger.info("Infrastructure: registered hold-page ingress for *.#{base}")
          :ok

        {:error, reason} ->
          Logger.warning("Infrastructure: hold-page upload failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  @doc """
  Pure Traefik dynamic-config (YAML) for the hold pages. Public for testing.

  Three things, all named `hiab-hold` (Traefik namespaces routers, middlewares and
  services separately):

    * A router over every host under the base domain, at `priority: 1`. Priority is
      explicit and minimal because it is the entire mechanism: a deployment's own router
      is generated by the Docker provider with Traefik's default priority — the length
      of its rule — so it outranks this one whenever it exists, and this one answers
      only when it does not. A regexp rule would otherwise be LONG, and quietly
      outrank the real route.

      `tls: {}` and no `certResolver`, deliberately. The wildcard the self ingress
      provisions already authenticates these names, and Traefik picks a stored
      certificate by SNI regardless of which router asked for it; naming a resolver here
      would instead open an ACME order per held hostname — including for names that
      exist only because someone mistyped one.

    * An `errors` middleware, which the websecure entrypoint attaches to every router
      (see the Traefik template) so that an upstream 502/504 is answered with the hold
      page too. 503 is deliberately NOT in the list: the catch-all's own pages are 503,
      and including it would send every one of them back through the proxy to re-render
      itself. Traefik keeps the upstream's status code and takes only the body, so the
      client still sees the 502 that was real.

    * The service, pointing back at this container over the internal network — the same
      backend the self ingress uses, because the pages are rendered by the plane.
  """
  def hold_ingress_yaml(base_domain, service_url) do
    r = @hold_router

    Enum.join(
      [
        "http:",
        "  routers:",
        "    #{r}:",
        # Single-quoted, unlike every other line here: the rule is a regexp whose dot
        # escapes are backslashes, which a YAML double-quoted scalar reads as escape
        # sequences of its own -- and a parse error in this file takes the whole dynamic
        # config down with it. A single-quoted scalar has no escapes at all.
        "      rule: 'HostRegexp(`#{wildcard_regexp(base_domain)}`)'",
        "      priority: 1",
        "      entryPoints:",
        "        - websecure",
        "      service: #{r}",
        "      tls: {}",
        "  middlewares:",
        "    #{r}:",
        "      errors:",
        "        status:",
        "          - \"502\"",
        "          - \"504\"",
        "        service: #{r}",
        "        query: \"/_hiab/hold/{status}\"",
        "  services:",
        "    #{r}:",
        "      loadBalancer:",
        "        servers:",
        "          - url: \"#{service_url}\""
      ],
      "\n"
    ) <> "\n"
  end

  # "any host under this domain", as a Go regexp: `^.+\.example\.com$`. The only
  # character a hostname may contain that a regexp reads as syntax is the dot, and
  # leaving it unescaped would widen the match to hosts that merely resemble the base
  # domain -- `notexample.com` for `example.com`.
  defp wildcard_regexp(base_domain) do
    "^.+" <> String.replace("." <> base_domain, ".", "\\.") <> "$"
  end

  # The URL Traefik uses to reach THIS container, over the internal network.
  #
  # Overridable with `config :homelab, :self_service_url` for the same reason
  # `containerized?/0` is overridable: the inference below is a probe, and a test (or
  # an install where $HOSTNAME is not the container id) can state the answer instead.
  defp self_service_url do
    case Application.get_env(:homelab, :self_service_url) do
      url when is_binary(url) and url != "" -> url
      _ -> discover_self_service_url()
    end
  end

  # The container's own name (resolved by Docker DNS on `homelab-iab-internal`),
  # discovered by inspecting self via $HOSTNAME (the short container id).
  defp discover_self_service_url do
    with host when is_binary(host) and host != "" <- System.get_env("HOSTNAME"),
         {:ok, %{"Name" => name}} when is_binary(name) <- Client.get("/containers/#{host}/json") do
      "http://#{String.trim_leading(name, "/")}:4000"
    else
      _ -> nil
    end
  end

  @closed_file "closed.yml"

  @doc """
  Has Traefik answer 503 for `routes` and no others: those of apps whose running container
  lacks the SSO or LAN only check they are to have
  (`Homelab.Deployments.SpecBuilder.unguarded_routes/2`). `others` are the routers of every
  other app, which are to go on as they do (`Homelab.Infrastructure.ClosedRoutes`).

  Such a container is also taken off the network Traefik reaches it on, and that alone is
  not enough everywhere. Traefik falls back to any other network of a container when the one
  its labels name is missing, and it is on the space's network in a few spaces
  (`sync_traefik_tenant_networks/0`), which an app cannot be taken off: it needs its
  database.

  The file is only written when the routes are others than before. Traefik can read the
  directory while Docker replaces it, and then closes none of them until its next reload,
  about two seconds later.
  """
  @spec close_routes([SpecBuilder.router()], [ClosedRoutes.other()]) :: :ok | {:error, term()}
  def close_routes(routes, others) do
    content = ClosedRoutes.yaml(routes, others)

    case read_dynamic_config(@closed_file) do
      {:ok, ^content} -> :ok
      :missing when routes == [] -> :ok
      {:error, reason} -> {:error, reason}
      _missing_or_another -> upload_dynamic_config(@closed_file, content)
    end
  end

  # Writes `filename` into Traefik's dynamic-config dir unless it has this content already.
  #
  # Docker unpacks an archive over a file by deleting it and creating it again, and Traefik
  # reads the whole dir at the first change it sees. Read between the two, the file is not
  # there: without `hold.yml` every app's router names a middleware that does not exist and
  # answers 404 until Traefik's next reload about two seconds later. HIAB makes sure of these
  # files every few minutes, so writing one that has not changed would do that all day.
  defp put_dynamic_config(filename, content) do
    case read_dynamic_config(filename) do
      {:ok, ^content} -> :unchanged
      {:error, reason} -> {:error, reason}
      _missing_or_another -> upload_dynamic_config(filename, content)
    end
  end

  defp read_dynamic_config(filename) do
    path = URI.encode_www_form(Path.join(@traefik_dynamic_dir, filename))

    case Client.get("/containers/homelab-traefik/archive?path=#{path}") do
      {:ok, tar} when is_binary(tar) ->
        with {:error, _not_one_file} <- untar_one(tar), do: :unreadable

      {:error, {:not_found, _body}} ->
        :missing

      {:ok, other} ->
        {:error, {:dynamic_config_unreadable, filename, other}}

      {:error, reason} ->
        {:error, {:dynamic_config_unreadable, filename, reason}}
    end
  end

  defp upload_dynamic_config(filename, content) do
    tar = dynamic_config_tar(filename, content)
    Client.upload_archive("homelab-traefik", @traefik_dynamic_dir, tar)
  end

  # A single-file uncompressed tar for the container archive endpoint (mirrors the
  # registry htpasswd upload). Extracted at `/dynamic`, so Traefik's file watcher
  # loads it.
  defp dynamic_config_tar(filename, content) do
    dir =
      Path.join(System.tmp_dir!(), "homelab-traefik-dyn-#{System.unique_integer([:positive])}")

    tar_path = dir <> ".tar"

    try do
      File.mkdir_p!(dir)
      file = Path.join(dir, filename)
      File.write!(file, content)

      :ok =
        :erl_tar.create(tar_path, [{String.to_charlist(filename), String.to_charlist(file)}], [])

      File.read!(tar_path)
    after
      File.rm_rf(dir)
      File.rm(tar_path)
    end
  end

  @dns_token_env "TRAEFIK_DNS_API_TOKEN"
  @dns_provider "cloudflare"

  # The DNS-01 credential, in precedence order. `acme_email/0` below is also read from
  # Settings, so ACME config living in the database is the existing shape here rather
  # than a new one.
  #
  #   1. #{@dns_token_env} — an env var set at boot still wins, so an instance that
  #      supplies it from a Docker/Swarm secret is unaffected by anything below.
  #   2. `acme_dns_api_token` — set in the UI, for an operator whose Cloudflare
  #      credential for ACME is not the one they sync domains with.
  #   3. `cloudflare_api_token` — the token the DNS & Domains page already collects.
  #
  # (3) is the case worth naming. lego needs `Zone:Zone:Read` + `Zone:DNS:Edit`, which
  # is exactly the union of what this token is already used for when Cloudflare is the
  # public DNS provider: `DnsProviders.Cloudflare` POSTs, PUTs and DELETEs records with
  # it, and `Registrars.Cloudflare` lists zones with it. Reusing it also moves the
  # secret nowhere new — the env var already ends up in Traefik's environment as
  # `CF_DNS_API_TOKEN` either way.
  #
  # The exception is a registrar-ONLY configuration, where a `Zone:Read` token is a
  # legitimate thing to have stored: handing that to lego yields ACME 403s. That is why
  # (2) exists as somewhere to put the right credential without disturbing (3).
  #
  # `get_cached/2` rather than `get/2`, because this runs before the branch that decides
  # whether Traefik can be provisioned at all, and that decision must not depend on the
  # Repo being reachable: `GatewayProvisioner.safe_ensure_traefik/0` rescues, so a DB
  # error here would come back as an opaque `{:error, message}` in place of
  # `:dns_token_missing` and the "no token" steady state would read as a fault. The
  # cache is authoritative for this key in practice — `set/3` writes through it, so a
  # token saved in the UI is visible to the very next tick, and `warm_cache/0` reloads
  # every setting at boot.
  defp dns_api_token do
    case dns_token_source() do
      {_source, token} -> token
      nil -> nil
    end
  end

  @doc """
  Which credential `ensure_traefik/0` would use for DNS-01 right now, as
  `{source, token}` — or `nil` when no source holds one and Traefik cannot be
  provisioned.

  Public so the settings UI can name the source in effect rather than restating this
  precedence and drifting from it.
  """
  @spec dns_token_source() :: {:env | :acme_setting | :cloudflare_setting, String.t()} | nil
  def dns_token_source do
    cond do
      token = presence(System.get_env(@dns_token_env)) ->
        {:env, token}

      token = presence(Homelab.Settings.get_cached("acme_dns_api_token")) ->
        {:acme_setting, token}

      token = presence(Homelab.Settings.get_cached("cloudflare_api_token")) ->
        {:cloudflare_setting, token}

      true ->
        nil
    end
  end

  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp presence(_), do: nil

  @tls_enforced_setting "tls_enforced"

  @doc """
  Whether the HTTP->HTTPS redirect is switched on.

  A latch, not a live reading. `CertManager` sets it the first time it observes a real
  certificate on the base domain, and nothing clears it automatically: a cert that later
  breaks is a reason to shout, never a reason to quietly start serving the control plane
  over plain HTTP to whoever is on the network.

  Clearing it is an explicit act — Settings -> Danger Zone.
  """
  @spec tls_enforced?() :: boolean()
  def tls_enforced?, do: Homelab.Settings.get_cached(@tls_enforced_setting) == "true"

  @doc "The settings key holding the TLS-enforcement latch."
  def tls_enforced_setting, do: @tls_enforced_setting

  @doc """
  Force-recreates Traefik from the current template, whatever the drift check thinks.

  `ensure_traefik/0` cannot do this. Its drift test is `desired ⊄ actual`, which is
  what makes every flag this module adds safe to add — but it also means a template
  that has LOST a flag is still a subset of what is running, so the proxy is left
  alone. Removing the HTTP->HTTPS redirect is exactly that case, and it is the only
  caller: everything else here only ever grows the command.

  The new image is pulled first, and the running proxy keeps running until the new one
  does: every route on the host goes through it. A failed pull, or a new proxy that does
  not start, leaves the running one as it was and returns the error.
  """
  @spec recreate_gateway() :: {:ok, term()} | {:error, term()}
  def recreate_gateway do
    with {:ok, template} <- build_traefik_template(),
         :ok <- pull(template),
         {:ok, _started} = started <-
           one_at_a_time(@traefik, fn -> put_system_container(@traefik, template) end) do
      _ = ensure_self_ingress()
      with :ok <- sync_traefik_networks(), do: started
    end
  end

  @doc """
  Records that a real certificate has been seen, switching the redirect on from the
  next `ensure_traefik/0` onwards. Idempotent. `{:error, changeset}` when the write is
  refused, and the redirect stays off.
  """
  @spec enforce_tls() :: :ok | {:error, Ecto.Changeset.t()}
  def enforce_tls do
    if tls_enforced?() do
      :ok
    else
      with {:ok, _setting} <-
             Homelab.Settings.set(@tls_enforced_setting, "true", category: "tls") do
        Logger.info("Infrastructure: certificate confirmed — enabled the HTTP->HTTPS redirect")
        :ok
      end
    end
  end

  defp redirect_cmd do
    if tls_enforced?() do
      [
        "--entryPoints.web.http.redirections.entryPoint.to=websecure",
        "--entryPoints.web.http.redirections.entryPoint.scheme=https"
      ]
    else
      []
    end
  end

  @acme_email_setting "acme_email"

  @doc "The settings key holding the address Traefik registers with Let's Encrypt."
  def acme_email_setting, do: @acme_email_setting

  @doc """
  The address Traefik registers its Let's Encrypt account with, or `nil` while none is
  set. Only the operator sets it (Settings -> DNS & Domains -> TLS certificates); there
  is no derived default, so ACME never registers an address nobody gave.

  `get_cached/2` for the same reason as `dns_token_source/0`: it is read on the way to
  deciding whether Traefik can be provisioned, and `set/3` writes through the cache.
  """
  @spec acme_email() :: String.t() | nil
  def acme_email, do: presence(Homelab.Settings.get_cached(@acme_email_setting))

  @doc """
  Saves the ACME email after checking it is one address Let's Encrypt can accept as a
  `mailto:` contact (RFC 8555 §7.3 refuses the account with `invalidContact` otherwise):
  a local part with no whitespace or separators, one `@`, and a domain that is a
  hostname with at least two labels.
  """
  @spec put_acme_email(String.t()) :: {:ok, String.t()} | {:error, :invalid_email | term()}
  def put_acme_email(value) when is_binary(value) do
    email = String.trim(value)

    if valid_acme_email?(email) do
      case Homelab.Settings.set(@acme_email_setting, email, category: "tls") do
        {:ok, _setting} -> {:ok, email}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_email}
    end
  end

  @doc """
  Saves, as the ACME email, the address of the Let's Encrypt account Traefik already
  holds, when no ACME email is set. A no-op once one is set, so an address the operator
  saves is never replaced.

  An install from before the setting existed registered its account as whatever HIAB
  passed in `acme.email` at the time — `admin@<base domain>` unless the setting had been
  written by hand. Traefik keeps using that stored account whatever the flag says later:
  it builds a new account only when the stored one has no email
  (`pkg/provider/acme/provider.go`, `initAccount`). So the stored account, not the flag,
  is what such an install is registered as, and adopting it keeps the install requesting
  and renewing certificates across the upgrade instead of holding them back.

  An install with no stored account, or one Traefik registered with no contact, has
  nothing to adopt and stays held back until the operator sets an address.

  The adoption is logged and put on the activity feed. Returns `:ok`, or `{:error, reason}`
  when the account exists but cannot be read (`registered_acme_email/0`) or the adopted
  address cannot be saved.
  """
  @spec adopt_registered_acme_email() :: :ok | {:error, term()}
  def adopt_registered_acme_email do
    if acme_email(), do: :ok, else: adopt(registered_acme_email())
  end

  defp adopt({:ok, nil}), do: :ok

  defp adopt({:ok, email}) do
    case put_acme_email(email) do
      {:ok, saved} ->
        message =
          "Adopted #{saved} as the ACME email: Traefik's existing Let's Encrypt account " <>
            "is registered with it (#{@acme_storage})"

        Logger.info("Infrastructure: #{message}")
        ActivityLog.info("infrastructure", message, %{email: saved})
        :ok

      {:error, reason} ->
        {:error, {:acme_email_adoption_failed, email, reason}}
    end
  end

  defp adopt({:error, _reason} = error), do: error

  @doc """
  The email of the Let's Encrypt account Traefik holds for the `letsencrypt` resolver,
  read from `#{@acme_storage}` in the `homelab-traefik` container. Traefik's store is a
  JSON object keyed by resolver name, each `{"Account": {"Email": ...}, "Certificates":
  [...]}` (`pkg/provider/acme/local_store.go`, `account.go`).

    * `{:ok, email}` — an account registered with that address.
    * `{:ok, nil}` — no account to adopt: no Traefik container, no file, an empty file,
      no `letsencrypt` entry, or an account with no email.
    * `{:error, {:acme_account_unreadable, reason}}` — Docker could not hand the file over.
    * `{:error, {:acme_account_unparseable, reason}}` — the file is not a tar of one
      JSON object in Traefik's shape.
    * `{:error, {:acme_account_email_invalid, email}}` — the account's address is not one
      `put_acme_email/1` would accept.
  """
  @spec registered_acme_email() :: {:ok, String.t() | nil} | {:error, term()}
  def registered_acme_email do
    with {:ok, store} <- acme_store() do
      store |> Map.get("letsencrypt") |> stored_email() |> checked_email()
    end
  end

  @doc """
  What Traefik keeps in `#{@acme_storage}`: a map keyed by resolver name, empty when there is
  no Traefik container or no file.

  It holds private keys, and errors are logged. So an error says what is wrong with the file
  and has nothing of what is in it.
  """
  @spec acme_store() :: {:ok, map()} | {:error, term()}
  def acme_store do
    path = "/containers/homelab-traefik/archive?path=#{URI.encode_www_form(@acme_storage)}"

    case Client.get(path) do
      {:ok, tar} when is_binary(tar) ->
        with {:ok, json} <- untar_one(tar), do: decode_store(json)

      {:ok, _other} ->
        {:error, {:acme_account_unparseable, :not_a_tar}}

      {:error, {:not_found, _body}} ->
        {:ok, %{}}

      {:error, reason} ->
        {:error, {:acme_account_unreadable, reason}}
    end
  end

  defp checked_email({:ok, nil}), do: {:ok, nil}

  defp checked_email({:ok, email}) do
    if valid_acme_email?(email),
      do: {:ok, email},
      else: {:error, {:acme_account_email_invalid, email}}
  end

  defp checked_email(:error), do: {:error, {:acme_account_unparseable, :unexpected_shape}}

  defp untar_one(tar) do
    case :erl_tar.extract({:binary, tar}, [:memory]) do
      {:ok, [{_name, contents}]} -> {:ok, contents}
      {:ok, entries} -> {:error, {:acme_account_unparseable, {:entries, length(entries)}}}
      {:error, reason} -> {:error, {:acme_account_unparseable, reason}}
    end
  end

  # Traefik leaves the file empty until it first saves something.
  defp decode_store(json) do
    if String.trim(json) == "" do
      {:ok, %{}}
    else
      case Jason.decode(json) do
        {:ok, store} when is_map(store) -> {:ok, store}
        {:ok, _other} -> {:error, {:acme_account_unparseable, :unexpected_shape}}
        {:error, %{position: at}} -> {:error, {:acme_account_unparseable, {:not_json, at}}}
      end
    end
  end

  defp stored_email(nil), do: {:ok, nil}
  defp stored_email(%{"Account" => nil}), do: {:ok, nil}
  defp stored_email(%{"Account" => %{"Email" => email}}) when email in [nil, ""], do: {:ok, nil}
  defp stored_email(%{"Account" => %{"Email" => email}}) when is_binary(email), do: {:ok, email}

  defp stored_email(%{"Account" => %{} = account}) when not is_map_key(account, "Email"),
    do: {:ok, nil}

  defp stored_email(%{} = resolver) when not is_map_key(resolver, "Account"), do: {:ok, nil}
  defp stored_email(_other), do: :error

  @email_local_part ~r/^[^\s@,;:<>()\[\]"\\]+$/

  defp valid_acme_email?(email) do
    case String.split(email, "@") do
      [local, domain] ->
        Regex.match?(@email_local_part, local) and
          Hostname.normalize(domain) == String.downcase(domain) and
          Hostname.valid?(domain)

      _ ->
        false
    end
  end

  @doc """
  Whether to hand Traefik an ACME resolver at all.

  Held back until both hold:

    * an ACME email is set (`acme_email/0`). Let's Encrypt is never given an address the
      operator did not give.
    * the base domain resolves, because Let's Encrypt rate-limits *failures*
      (5/hour/hostname) and a domain that is still propagating cannot be validated by
      any challenge type. Attempting anyway spends the budget that the successful
      attempt will need. See `Homelab.Networking.DnsReadiness`, which fails open.
  """
  @spec acme_ready?() :: boolean()
  def acme_ready? do
    base = Homelab.Config.base_domain()

    cond do
      is_nil(acme_email()) ->
        Logger.info(
          "Infrastructure: no ACME email is set — holding ACME back until one is saved in " <>
            "Settings -> DNS & Domains -> TLS certificates. Serving plain HTTP until then."
        )

        false

      DnsReadiness.resolves?(base) ->
        true

      true ->
        Logger.info(
          "Infrastructure: #{inspect(base)} does not resolve yet — holding ACME back so a " <>
            "propagating domain does not spend the Let's Encrypt failure budget. Serving " <>
            "plain HTTP until it does."
        )

        false
    end
  end

  # The `letsencrypt` resolver, appended only when `acme_ready?/0` says an email is set and
  # the domain can actually be validated.
  #
  # All of it or none of it, storage included. Any `--certificatesresolvers.letsencrypt.*`
  # flag defines the resolver, and Traefik builds an ACME provider for every resolver it
  # has. That provider registers a Let's Encrypt account the first time a router names the
  # resolver or a stored certificate is due for renewal, and it registers BEFORE it checks
  # that a challenge is configured, with whatever `acme.email` it was given, empty
  # included (`pkg/provider/acme/provider.go`, `getClient` and `initAccount`, v3.6.25).
  # A deployment's routers name `letsencrypt` when it is deployed while ACME is ready
  # (`SpecBuilder`), and keep naming it after ACME is held back, because labels are fixed
  # at container create. So a resolver defined while held back is an account registered
  # with no contact, again on every attempt.
  defp acme_cmd(acme_email) when is_binary(acme_email) do
    # The recursive resolver(s) lego uses for its DNS-01 propagation pre-check.
    # On a DNSSEC-signed zone (e.g. any Cloudflare zone) the provider returns a
    # SIGNED "no-TXT" NSEC for the challenge name, which validating resolvers
    # like 1.1.1.1 cache for the SOA-minimum TTL (often 1800s) — far longer than
    # the pre-check timeout — so the check never sees the freshly-created TXT and
    # issuance stalls. Point this at the zone's AUTHORITATIVE nameservers, which
    # never serve a stale negative for their own records, e.g.
    #   TRAEFIK_DNS_RESOLVERS=sid.ns.cloudflare.com:53,elle.ns.cloudflare.com:53
    resolvers = System.get_env("TRAEFIK_DNS_RESOLVERS", "1.1.1.1:53")

    [
      "--certificatesresolvers.letsencrypt.acme.storage=#{@acme_storage}",
      "--certificatesresolvers.letsencrypt.acme.email=#{acme_email}",
      "--certificatesresolvers.letsencrypt.acme.dnschallenge=true",
      "--certificatesresolvers.letsencrypt.acme.dnschallenge.provider=#{@dns_provider}",
      "--certificatesresolvers.letsencrypt.acme.dnschallenge.resolvers=#{resolvers}"
    ] ++ propagation_check_cmd()
  end

  # lego does a LOCAL "has the TXT propagated?" pre-check before telling LE to
  # validate. On a host with a caching/intercepting resolver (Pi-hole,
  # systemd-resolved — common in a homelab) that pre-check reads stale/negative
  # answers and times out, even though the record is live at the authoritative
  # NS. The REAL validation is done by Let's Encrypt's servers against the
  # authoritative NS directly (never the local cache), so skipping the local
  # pre-check is safe here. Enable with TRAEFIK_DNS_DISABLE_PROPAGATION_CHECK=true.
  #
  # With the active check disabled, lego notifies LE after a FIXED delay instead of
  # polling. The default is 0s, which rushes LE before Cloudflare has served the
  # freshly-written TXT — so a base+wildcard cert (both at `_acme-challenge.<domain>`)
  # can validate one and 403 the other. A short delay lets both records propagate to
  # the authoritative NS first. Defaults to 30s whenever the check is disabled;
  # override with TRAEFIK_DNS_DELAY_BEFORE_CHECK.
  defp propagation_check_cmd do
    disable_check? = System.get_env("TRAEFIK_DNS_DISABLE_PROPAGATION_CHECK") in ~w(true 1)
    delay = System.get_env("TRAEFIK_DNS_DELAY_BEFORE_CHECK") || if(disable_check?, do: "30s")

    disable_flag =
      if disable_check?,
        do: ["--certificatesresolvers.letsencrypt.acme.dnschallenge.disablepropagationcheck=true"],
        else: []

    delay_flag =
      if delay in [nil, ""],
        do: [],
        else: ["--certificatesresolvers.letsencrypt.acme.dnschallenge.delaybeforecheck=#{delay}"]

    disable_flag ++ delay_flag
  end

  # Builds the Traefik template with a wildcard DNS-01 ACME resolver. The DNS provider
  # API token comes from `dns_api_token/0` and is injected as container env — never
  # HTTP-01, and never provisioned without a token.
  defp build_traefik_template do
    case dns_api_token() do
      token when is_binary(token) and token != "" ->
        # Before `acme_ready?/0` reads the email, so an install whose Traefik already
        # holds a Let's Encrypt account keeps its resolver instead of being held back.
        # An account that cannot be read stops the build here, leaving the running proxy
        # as it is.
        with :ok <- adopt_registered_acme_email(),
             {:ok, swarm_cmd} <- swarm_provider_cmd() do
          # Both of these are additive, and that is load-bearing.
          # `traefik_config_drifted?/2` is `desired ⊄ actual`, so a template that GAINS
          # flags forces the recreate that applies them, while one that loses them is
          # still a subset and leaves the running proxy alone. Every transition here is
          # therefore one-way — ACME off→on, redirect off→on — and an install that
          # already enforces HTTPS is never walked backwards into plain HTTP by this code.
          acme_cmd = if acme_ready?(), do: acme_cmd(acme_email()), else: []

          template =
            @system_templates
            |> Map.fetch!("traefik")
            |> Map.update!(
              :command,
              &(&1 ++ acme_cmd ++ redirect_cmd() ++ swarm_cmd)
            )
            |> Map.put(:env, ["CF_DNS_API_TOKEN=#{token}"])

          {:ok, template}
        end

      _ ->
        # WARN, not error. A LAN-only install with no DNS token is a supported
        # configuration, not a fault: it is the expected-normal return on a correctly
        # configured token-less host, and every routed deploy asks this question. At
        # error severity a steady state reads as a failure worth investigating.
        Logger.warning(
          "Infrastructure: no DNS-01 credential (#{@dns_token_env}, acme_dns_api_token, " <>
            "or cloudflare_api_token) — cannot provision Traefik with wildcard DNS-01 TLS"
        )

        {:error, :dns_token_missing}
    end
  end

  # Under Swarm, Traefik reads labels from SERVICES, not from the task containers —
  # a job the `docker` provider cannot do, since it only ever watches containers.
  # The Swarm orchestrator puts the traefik.* labels on the service (where Swarm
  # wants them), so without this provider the tasks Traefik sees carry no labels at
  # all and a deployment's routers are silently never discovered.
  #
  # Gated on the DAEMON's swarm state rather than the selected orchestrator: the
  # provider talks to the swarm API, so it is exactly usable when swarm is active,
  # and it costs nothing while no services exist. `providers.docker` stays enabled
  # alongside it — an adopted stack's containers are still plain containers and
  # route by container label.
  # Manager-ness: Traefik's swarm provider polls the Swarm control plane for services,
  # which a worker node cannot answer.
  #
  # A daemon that cannot be asked stops the build: a Traefik created without the
  # provider on a manager would never discover a Swarm deployment's routers.
  defp swarm_provider_cmd do
    case Network.swarm_manager() do
      {:ok, true} ->
        {:ok,
         [
           "--providers.swarm=true",
           "--providers.swarm.exposedbydefault=false",
           # Same fallback as the docker provider, for the same reason: a task whose
           # `traefik.swarm.network` label misses resolves to its first attached
           # network rather than the one Traefik is on.
           "--providers.swarm.network=#{@network}"
         ]}

      {:ok, false} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Runs `fun`, which may replace the container named `container`, while nothing else does.
  # The gateway provisioner and a release of a routed app both look at Traefik in the first
  # seconds after HIAB starts, and would both replace one that is out of date, each renaming
  # and removing the containers of the other. The one that waits looks at what the first left.
  #
  # `fun` pulls no image: that can take minutes, and a page may be what waits.
  #
  # The lock goes when the process that holds it does.
  defp one_at_a_time(container, fun),
    do: :global.trans({{__MODULE__, container}, self()}, fun, [node()])

  # Like provision_template/2, but force-recreates Traefik when its running
  # command/env drifts from the desired ACME config, or when it does not publish every
  # port the template binds — otherwise the idempotent "already running" short-circuit
  # would never apply a challenge-type change, or leave a proxy without 443 as it is.
  defp ensure_traefik_current(template) do
    with {:ok, _why} <- replace_traefik_for(template),
         :ok <- pull(template) do
      one_at_a_time(@traefik, fn -> replace_traefik(template) end)
    end
    |> case do
      :up_to_date -> {:ok, :already_running}
      result -> result
    end
  end

  defp replace_traefik(template) do
    with {:ok, why} <- replace_traefik_for(template) do
      Logger.info("Infrastructure: #{why}, creating it anew")
      put_system_container(@traefik, template)
    end
  end

  # `{:ok, why}` when Traefik has to be created, or replaced by a new one.
  defp replace_traefik_for(template) do
    case Client.get("/containers/#{@traefik}/json") do
      {:ok, %{"State" => %{"Running" => true}, "Config" => _} = inspected} ->
        if outdated = outdated(inspected, template), do: {:ok, outdated}, else: :up_to_date

      {:ok, _stopped} ->
        {:ok, "Traefik is not running"}

      {:error, {:not_found, _}} ->
        {:ok, "there is no Traefik"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # What a running Traefik has to be replaced for, or nil.
  defp outdated(%{"Config" => config} = inspected, template) do
    unpublished = unpublished_ports(inspected, template)

    cond do
      unpublished != [] -> "Traefik does not publish #{Enum.join(unpublished, ", ")}"
      traefik_config_drifted?(config, template) -> "Traefik ACME config drift detected"
      true -> nil
    end
  end

  @doc """
  Whether a running Traefik is as `ensure_traefik/0` would start it:
  `{:error, :due_for_replacement}` when the next call replaces it, which stops the traffic
  of every app until the new one serves, or until a new one that does not start is given up
  on. `:ok` for one that `ensure_traefik/0` leaves alone, for want of a DNS token, and when
  another gateway is used.
  """
  @spec traefik_up_to_date() :: :ok | {:error, term()}
  def traefik_up_to_date do
    with Homelab.Gateways.Traefik <- Homelab.Config.gateway(),
         {:ok, template} <- build_traefik_template(),
         {:ok, inspected} <- Client.get("/containers/#{@traefik}/json") do
      if get_in(inspected, ["State", "Running"]) == true and outdated(inspected, template),
        do: {:error, :due_for_replacement},
        else: :ok
    else
      {:error, :dns_token_missing} -> :ok
      {:error, {:not_found, _body}} -> :ok
      {:error, reason} -> {:error, reason}
      _other_gateway -> :ok
    end
  end

  # The template's ports a running container has no host binding for. `HostConfig` lists a
  # binding the daemon dropped all the same; `NetworkSettings.Ports` is what it published.
  defp unpublished_ports(inspected, template) do
    published = get_in(inspected, ["NetworkSettings", "Ports"]) || %{}

    template.ports
    |> Enum.map(&port_key/1)
    |> Enum.filter(&(Map.get(published, &1) in [nil, []]))
  end

  # `desired ⊄ actual`, plus the one flag set that is recreated even though it is a
  # superset: a resolver with no email, which registers contact-less accounts for as long
  # as it runs (see `acme_cmd/1`). The template never renders it, but an earlier one did
  # while ACME was held back, and the subset test alone would leave that proxy running.
  defp traefik_config_drifted?(config, template) do
    actual_cmd = config["Cmd"] || []
    actual_env = config["Env"] || []
    desired_cmd = template.command
    desired_env = Map.get(template, :env, [])

    not (subset?(desired_cmd, actual_cmd) and subset?(desired_env, actual_env)) or
      contactless_resolver?(actual_cmd)
  end

  @resolver_flag "--certificatesresolvers.letsencrypt."
  @email_flag "--certificatesresolvers.letsencrypt.acme.email="

  defp contactless_resolver?(cmd) do
    Enum.any?(cmd, &String.starts_with?(&1, @resolver_flag)) and
      not Enum.any?(cmd, &(String.starts_with?(&1, @email_flag) and &1 != @email_flag))
  end

  defp subset?(desired, actual) do
    desired_set = MapSet.new(desired)
    actual_set = MapSet.new(actual)
    MapSet.subset?(desired_set, actual_set)
  end

  def provision_service(service_key) when is_map_key(@system_templates, service_key) do
    template = Map.fetch!(@system_templates, service_key)
    container_name = "homelab-#{service_key}"

    with :ok <- ensure_network(@network) do
      Logger.info("Infrastructure: provisioning #{template.name}")
      provision_template(container_name, template)
    end
  end

  def provision_service(_), do: {:error, :unknown_service}

  def available_services do
    Enum.map(@system_templates, fn {key, tmpl} ->
      %{key: key, name: tmpl.name, image: tmpl.image}
    end)
  end

  defp provision_template(container_name, template) do
    start = fn -> start_existing(container_name) end

    with :no_usable_container <- one_at_a_time(container_name, start),
         :ok <- pull(template),
         do: one_at_a_time(container_name, fn -> start_or_put(container_name, template) end)
  end

  defp start_or_put(container_name, template) do
    with :no_usable_container <- start_existing(container_name),
         do: put_system_container(container_name, template)
  end

  defp start_existing(container_name) do
    case Client.get("/containers/#{container_name}/json") do
      {:ok, %{"State" => %{"Running" => true}}} ->
        {:ok, :already_running}

      {:ok, _} ->
        case Client.post("/containers/#{container_name}/start") do
          {:ok, _} ->
            {:ok, :started}

          {:error, _reason} ->
            Logger.warning("Infrastructure: stale container #{container_name} does not start")
            :no_usable_container
        end

      {:error, {:not_found, _}} ->
        :no_usable_container

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp pull(template) do
    Logger.info("Infrastructure: pulling image #{template.image}...")

    with {:error, reason} <-
           Client.post_stream("/images/create?fromImage=#{URI.encode(template.image)}") do
      Logger.error("Infrastructure: failed to pull #{template.image}: #{inspect(reason)}")
      {:error, {:pull_failed, template.image, reason}}
    end
  end

  # Creates and starts the system container `name`, replacing the one holding the name if
  # there is one. The image is pulled before (`pull/1`), so a failed pull changes nothing; a
  # container being replaced keeps running until its replacement does (`ContainerReplace`).
  defp put_system_container(name, template) do
    # Read while the container being replaced still runs.
    networks = networks_to_start_on(name)

    start = fn id ->
      join_before_start(id, networks)
      Client.post("/containers/#{id}/start")
    end

    case ContainerReplace.put(name, system_owner(template), create_fun(name, template), start) do
      {:ok, _id} ->
        Logger.info("Infrastructure: #{template.name} started")
        {:ok, :started}

      {:error, reason} ->
        {:error, {:create_failed, reason}}
    end
  end

  # Traefik serves an app over the app's route network, so a Traefik that starts on the
  # system network alone serves no app until it has been put on the others.
  defp networks_to_start_on(@traefik) do
    {route_networks, route_failures} = route_networks_wanted()
    {tenant_networks, tenant_failures} = tenant_networks_wanted()

    for {network, reason} <- route_failures ++ tenant_failures do
      Logger.warning(
        "Infrastructure: Traefik starts without what is behind #{inspect(network)}: " <>
          inspect(reason)
      )
    end

    route_networks ++ tenant_networks
  end

  defp networks_to_start_on(_name), do: []

  # One that cannot be joined does not keep Traefik from starting for the others.
  # `sync_traefik_networks/0`, which follows, tries it again and reports it.
  defp join_before_start(id, networks) do
    for network <- networks,
        {:error, reason} <-
          [Client.post("/networks/#{network}/connect", %{"Container" => id})] do
      Logger.warning(
        "Infrastructure: Traefik starts without network #{network}: #{inspect(reason)}"
      )
    end
  end

  defp system_owner(template),
    do: {"homelab.system.role", Map.fetch!(template.labels, "homelab.system.role")}

  defp create_fun(name, template) do
    body = container_body(template)
    fn -> ContainerReplace.create_named(name, body) end
  end

  defp port_key(port), do: "#{port["container"]}/#{port["protocol"] || "tcp"}"

  defp container_body(template) do
    # Keyed by port AND protocol, so a service needing both transports on one port
    # (Pi-hole's 53) contributes two distinct bindings instead of one silently
    # overwriting the other.
    port_bindings =
      Map.new(template.ports, &{port_key(&1), [%{"HostPort" => to_string(&1["host"])}]})

    mounts =
      Enum.map(template.volumes, fn v ->
        %{"Type" => v["type"], "Source" => v["source"], "Target" => v["target"]}
      end)

    %{
      "Image" => template.image,
      "Env" => Map.get(template, :env, []),
      "Labels" => template.labels,
      "Cmd" => template.command,
      # Docker before 29 publishes a bound port only when the container exposes it, and
      # drops the binding without an error otherwise. Traefik's image exposes 80, not 443.
      "ExposedPorts" => Map.new(port_bindings, fn {port, _} -> {port, %{}} end),
      "HostConfig" => %{
        "NetworkMode" => @network,
        "PortBindings" => port_bindings,
        "Mounts" => mounts,
        "RestartPolicy" => %{"Name" => "unless-stopped"}
      }
    }
  end

  @doc """
  Connects Traefik to a specific network so it can route traffic to containers on that network.
  Safe to call multiple times — skips if already connected.

  Returns `:ok` once Traefik is on the network, or when there is no Traefik container to
  connect. Otherwise `{:error, {:traefik_unreadable, reason}}` when Traefik cannot be
  inspected, or `{:error, {:traefik_not_connected, network, refusal}}` when the daemon
  refused the connect and Traefik is still not on the network.
  """
  def connect_traefik_to_network(network_name) do
    case traefik_attachments() do
      {:ok, _id, networks} when is_map_key(networks, network_name) ->
        :ok

      {:ok, traefik_id, _networks} ->
        Logger.info("Infrastructure: connecting Traefik to network #{network_name}")

        "/networks/#{network_name}/connect"
        |> Client.post(%{"Container" => traefik_id})
        |> settle_attachment(network_name, true, :traefik_not_connected)

      :absent ->
        :ok

      {:error, reason} ->
        {:error, {:traefik_unreadable, reason}}
    end
  end

  @doc """
  Disconnects Traefik from a network, severing the external route to whatever is on it.
  Safe to call multiple times — skips if not connected. Never touches workload containers.

  Returns `:ok` once Traefik is off the network, or when there is no Traefik container.
  Otherwise `{:error, {:traefik_unreadable, reason}}` when Traefik cannot be inspected, or
  `{:error, {:traefik_not_disconnected, network, refusal}}` when the daemon refused the
  disconnect and Traefik is still on the network.
  """
  def disconnect_traefik_from_network(network_name) do
    case traefik_attachments() do
      {:ok, traefik_id, networks} when is_map_key(networks, network_name) ->
        Logger.info("Infrastructure: disconnecting Traefik from network #{network_name}")

        "/networks/#{network_name}/disconnect"
        |> Client.post(%{"Container" => traefik_id, "Force" => true})
        |> settle_attachment(network_name, false, :traefik_not_disconnected)

      {:ok, _id, _networks} ->
        :ok

      :absent ->
        :ok

      {:error, reason} ->
        {:error, {:traefik_unreadable, reason}}
    end
  end

  # The daemon's answer to a connect or disconnect does not say whether Traefik ended up
  # where it was asked to be. A container already on the network is refused with 403
  # "endpoint with name … already exists in network …"; a disconnect of one that is not
  # on it with 500 "container … is not connected to network …", the same status a real
  # failure gets. So a refusal is settled by reading Traefik's networks again: in the
  # state asked for is success, anything else is the refusal.
  defp settle_attachment({:ok, _}, _network, _attached?, _failure), do: :ok

  defp settle_attachment({:error, refusal}, network, attached?, failure) do
    case traefik_attachments() do
      {:ok, _id, networks} when is_map_key(networks, network) == attached? -> :ok
      :absent when not attached? -> :ok
      _ -> {:error, {failure, network, refusal}}
    end
  end

  # Traefik's id and the networks it is on, `:absent` when there is no Traefik container.
  defp traefik_attachments do
    case Client.get("/containers/#{@traefik}/json") do
      {:ok, %{"Id" => id, "NetworkSettings" => %{"Networks" => networks}}}
      when is_map(networks) ->
        {:ok, id, networks}

      {:ok, body} ->
        {:error, {:unexpected_inspect_body, body}}

      {:error, {:not_found, _}} ->
        :absent

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The address of the running Traefik on HIAB's own network.

  `{:error, :traefik_not_running}` when there is no such container or it is stopped.
  """
  @spec traefik_address() :: {:ok, String.t()} | {:error, term()}
  def traefik_address do
    case Client.get("/containers/#{@traefik}/json") do
      {:ok,
       %{
         "State" => %{"Running" => true},
         "NetworkSettings" => %{"Networks" => %{@network => %{"IPAddress" => address}}}
       }}
      when is_binary(address) and address != "" ->
        {:ok, address}

      {:ok, %{"State" => %{"Running" => true}}} ->
        {:error, {:traefik_not_on_network, @network}}

      {:ok, _stopped} ->
        {:error, :traefik_not_running}

      {:error, {:not_found, _}} ->
        {:error, :traefik_not_running}

      {:error, reason} ->
        {:error, {:traefik_unreadable, reason}}
    end
  end

  @doc """
  Returns the list of network names Traefik is currently connected to.
  """
  def traefik_networks do
    case Client.get("/containers/homelab-traefik/json") do
      {:ok, %{"NetworkSettings" => %{"Networks" => networks}}} when is_map(networks) ->
        Map.keys(networks)

      _ ->
        []
    end
  end

  @doc """
  Puts Traefik and every running routed workload on the networks they meet on, after
  Traefik starts.

  Fail-closed: it deliberately does NOT re-attach unready, failed or orphaned
  deployments — that is the reconciler's job to enforce continuously. Nor is one whose
  container lacks the guard its access mode asks for (`:unguarded`); that is no failure
  here, because it is off the network on purpose.

  A deployment left off its network serves nothing on its route, so every deployment and
  every network is attempted, and `:ok` means all of them are where Traefik needs them.
  Otherwise `{:error, {:traefik_networks_not_synced, failures}}`: one `{route_network,
  {:deployment_not_published, deployment_id, reason}}` for each deployment that could not
  be published, then `sync_traefik_route_networks/0`'s and
  `sync_traefik_tenant_networks/0`'s failures.
  """
  def sync_traefik_networks do
    unpublished =
      for deployment <- Deployments.list_published_running(),
          {:error, reason} <- [Deployments.publish_deployment(deployment)],
          do: {RouteNetwork.name(deployment), {:deployment_not_published, deployment.id, reason}}

    not_synced(
      unpublished ++
        failures(sync_traefik_route_networks()) ++ failures(sync_traefik_tenant_networks())
    )
  end

  defp failures(:ok), do: []
  defp failures({:error, {:traefik_networks_not_synced, failures}}), do: failures

  defp not_synced([]), do: :ok
  defp not_synced(failures), do: {:error, {:traefik_networks_not_synced, failures}}

  @doc """
  Puts Traefik on the route network of every deployment that carries a route, and removes
  the route networks no deployment routes over any more
  (`Homelab.Deployments.RouteNetwork`).

  A route network left behind by a route switched off or a deployment deleted loses Traefik
  first, then goes once no container is on it. One that still holds a container is reported,
  `{network, {:network_in_use, network, names}}`, and not torn down.

  Every network is attempted. Returns `:ok` or `{:error, {:traefik_networks_not_synced,
  failures}}` listing `{network, reason}`; `{:route_networks, reason}` when the networks
  could not be listed.
  """
  def sync_traefik_route_networks do
    case route_networks() do
      {:ok, wanted, unwanted} ->
        synced =
          Enum.map(wanted, &{&1, connect_traefik_to_network(&1)}) ++
            Enum.map(unwanted, &{&1, RouteNetwork.remove(&1)})

        not_synced(for {network, {:error, reason}} <- synced, do: {network, reason})

      {:error, reason} ->
        not_synced([{:route_networks, reason}])
    end
  end

  # The route networks there are, those a deployment routes over and the others.
  #
  # The networks are listed before the deployments are read: a release creates a route
  # network after the deployment's row exists, so every network listed here that a
  # deployment wants has its row in the read that follows.
  defp route_networks do
    with {:ok, existing} <- Network.names_starting(RouteNetwork.prefix()) do
      wanted = MapSet.new(Deployments.list_route_carriers(), &RouteNetwork.name/1)
      {wanted, unwanted} = Enum.split_with(existing, &MapSet.member?(wanted, &1))
      {:ok, wanted, unwanted}
    end
  end

  defp route_networks_wanted do
    case route_networks() do
      {:ok, wanted, _unwanted} -> {wanted, []}
      {:error, reason} -> {[], [{:route_networks, reason}]}
    end
  end

  @doc """
  Attaches Traefik to the space networks it needs, and detaches it from every other one: the
  observability stack's, whose vmagent scrapes Traefik's metrics there, and that of the app
  forward auth asks, which may have no route of its own
  (`Homelab.Infrastructure.DialledApps.traefik_networks/0`).

  A TCP-routed workload created before route networks existed is still reached on its
  space's network, which its label names, so Traefik stays there until a release moves it
  onto its route network. When a workload's label cannot be read, Traefik stays too, and
  the failure is reported.

  The desired set is recomputed whole rather than diffed against what asked for it, so
  Traefik leaves a network on the next sync without anything having recorded why it was
  there. Only TENANT networks are considered: the system network and the proxy's own
  attachments are never candidates for removal here.

  Every network is attempted. Returns `:ok`, or `{:error, {:traefik_networks_not_synced,
  failures}}` listing `{network, reason}` for each network Traefik could not be moved onto
  or off; `{:prune, {:traefik_unreadable, reason}}` when its memberships could not be read
  for the prune.
  """
  def sync_traefik_tenant_networks do
    {desired, unread} = tenant_networks_wanted()
    connected = Enum.map(desired, &{&1, connect_traefik_to_network(&1)})

    pruned =
      case traefik_tenant_networks() do
        {:ok, networks} ->
          networks
          |> Enum.reject(&(&1 in desired))
          |> Enum.map(&{&1, disconnect_traefik_from_network(&1)})

        {:error, reason} ->
          [{:prune, {:error, {:traefik_unreadable, reason}}}]
      end

    not_synced(
      unread ++ for({network, {:error, reason}} <- connected ++ pruned, do: {network, reason})
    )
  end

  # The space networks Traefik has to be on, and what could not be read of that.
  defp tenant_networks_wanted do
    {routed_over, unread} = tenant_networks_routed_over()

    {Enum.uniq(routed_over ++ Stacks.scrape_networks() ++ DialledApps.traefik_networks()), unread}
  end

  # The space networks a running TCP-routed workload's label still names, and a
  # `{network, reason}` for each workload whose label could not be read. A netns child's
  # route is on its donor's container.
  defp tenant_networks_routed_over do
    Deployments.list_tcp_routed()
    |> Enum.filter(& &1.tenant)
    |> Enum.reduce({[], []}, fn deployment, {networks, unread} ->
      network = SpecBuilder.tenant_network(deployment.tenant)

      case Deployments.running_route_network(Netns.donor(deployment) || deployment) do
        {:ok, ^network} -> {[network | networks], unread}
        {:ok, _other} -> {networks, unread}
        {:error, reason} -> {[network | networks], unread ++ [{network, reason}]}
      end
    end)
  end

  # Traefik's CURRENT tenant-network memberships. The ingress network, the default bridge
  # and anything an operator attached by hand are all out of scope for the prune above.
  defp traefik_tenant_networks do
    case traefik_attachments() do
      {:ok, _id, networks} ->
        {:ok, networks |> Map.keys() |> Enum.filter(&SpecBuilder.tenant_network?/1)}

      :absent ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_network(network_name), do: Homelab.Docker.Network.ensure(network_name)
end
