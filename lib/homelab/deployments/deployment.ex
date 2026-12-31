defmodule Homelab.Deployments.Deployment do
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  alias Homelab.Deployments.GpuSpec
  alias Homelab.Deployments.Netns
  alias Homelab.Deployments.RuntimeSpec
  alias Homelab.Deployments.VolumeSpec
  alias Homelab.Networking.Hostname

  @statuses [:pending, :deploying, :running, :failed, :stopped, :removing]
  # Why a stopped deployment is stopped, when something recorded it. `:operator`: the
  # operator stopped it (`Deployments.stop_deployment/1`). `:donor_stopped`: it is a
  # netns child and the operator stopped its donor, which stops every child first.
  @stop_reasons [:operator, :donor_stopped]
  # Same set as AppTemplate.exposure_mode; stored as a string override here so a
  # single deployment can diverge from the (shared) template default.
  @exposure_modes ~w(private sso_protected public service host host_network)

  # Docker Engine's `RestartPolicy.Name` vocabulary. Swarm has a narrower one
  # (`none`/`on-failure`/`any`); the driver translates rather than the operator, since
  # "restart this unless I stopped it" is the intent either way.
  @restart_policies ~w(no on-failure always unless-stopped)

  schema "deployments" do
    field :status, Ecto.Enum, values: @statuses, default: :pending
    # When the row entered its current `status`: set on insert and by every write that
    # changes the status, and by nothing else. A write that leaves the status as it was
    # leaves it alone, and so does the reconciler's `last_reconciled_at` heartbeat, which
    # moves `updated_at` on every pass: the reconciler's timed sweeps read this instead.
    field :status_changed_at, :utc_datetime, autogenerate: {__MODULE__, :status_clock, []}
    # The status the row left at `status_changed_at`, written with it; nil for a row still
    # in the status it was inserted with. `:deploying` entered from `:running` is a
    # running workload that stopped reporting ready, not a deploy still coming up.
    field :status_changed_from, Ecto.Enum, values: @statuses
    # Set only with `status: :stopped` and no container, and cleared by every write that
    # gives the deployment a container or another status. A stop the operator made looks
    # the same on `status`/`external_id` as a release that rolled back a first deploy, and
    # a stack release starts the second but must leave the first stopped.
    field :stop_reason, Ecto.Enum, values: @stop_reasons
    field :external_id, :string
    field :domain, :string
    # Per-deployment overrides (nil = inherit the app_template default).
    # The image is here rather than on the template because templates are SHARED:
    # moving one deployment to a new version must not move every other tenant's.
    field :image_override, :string
    field :ports_override, {:array, :map}
    field :volumes_override, {:array, :map}
    field :exposure_mode_override, :string
    field :resource_limits_override, :map
    field :health_check_override, :map
    # nil = the platform default (`Access.default_restart_policy/0`).
    field :restart_policy_override, :string
    # Swarm only; nil = 1. Docker Engine has no replicas.
    field :replicas_override, :integer
    # nil = inherit the template. [] is NOT nil here: an empty entrypoint clears the
    # image's own, which is a real instruction rather than an absent value.
    field :command_override, {:array, :string}
    field :entrypoint_override, {:array, :string}
    field :network_aliases_override, {:array, :string}
    # Kernel privileges, per deployment (nil = inherit the template). Per-deployment
    # rather than template-only because a shared catalog template cannot know that
    # THIS instance is the one wired to the dongle on THIS host. Same nil-vs-[]
    # distinction as command/entrypoint: [] explicitly clears what the template adds.
    field :capabilities_add_override, {:array, :string}
    field :capabilities_drop_override, {:array, :string}
    field :devices_override, {:array, :map}
    field :sysctls_override, :map
    # Reverse-proxy options (sticky sessions, &c).
    field :proxy_options, :map, default: %{}
    # The container port the proxy forwards to. An explicit DECISION, never
    # inferred -- see SpecBuilder.routed_port/1. nil = fall back to the heuristic.
    field :routed_port, :integer
    # Additional path -> port routes, for an app serving a second protocol from a
    # second port (example.org: Laravel on 8000, Reverb websockets on 6001 at /app).
    # Each: %{"path_prefix" => "/app", "port" => 6001}.
    field :extra_routes, {:array, :map}, default: []
    # Additional HOST routes -- a second hostname (optionally path-scoped) reaching this
    # same container. The mirror of extra_routes: that is a second PATH to a second port,
    # this is a second HOST. Synapse needs it -- the homeserver answers on
    # matrix.example.com while example.com/.well-known/matrix/* serves the delegation
    # files that keep user ids as @you:example.com. Each: %{"host" => "example.com",
    # "path_prefix" => "/.well-known/matrix", "port" => nil}; path_prefix and port are
    # optional (port falls back to routed_port, e.g. a sibling app in a shared netns).
    field :additional_domains, {:array, :map}, default: []
    # Hostname-addressed TCP endpoints -- a database reachable as
    # `postgres-media.example.com` rather than as a published host port. The three fields
    # above are all HTTP routers; a database speaks its own wire protocol, so it needs a
    # Traefik TCP router matching on the TLS SNI name. Each:
    # %{"host" => "postgres-media.example.com", "port" => 5432, "source_range" => nil}.
    field :tcp_routes, {:array, :map}, default: []
    # Whether its names are published at the internal DNS provider only.
    field :internal_dns_only, :boolean, default: false
    # The donor CONTAINER id this child was last created against. Diverges from the
    # donor's current `external_id` the moment the donor is re-created, which is the
    # only signal that a child is unstartable — see Netns.stale?/2.
    field :netns_parent_external_id, :string
    field :computed_spec, :map
    field :last_reconciled_at, :utc_datetime
    field :error_message, :string
    # When the reconciler first found the running container without the guard the access
    # mode asks for (`SpecBuilder.unguarded_apps/2`), and nil once it no longer is.
    field :unguarded_at, :utc_datetime_usec

    # The app whose running container still has a route for an address of this one without
    # the check it is to have there, which keeps the address closed for both. Nil otherwise.
    belongs_to :closed_by, __MODULE__

    belongs_to :tenant, Homelab.Tenants.Tenant
    belongs_to :app_template, Homelab.Catalog.AppTemplate

    # Whose network namespace this container lives in (nil = its own). This is the
    # `network_mode: service:gluetun` shape: the child has no network stack, no ports
    # and no DNS name of its own — see Homelab.Deployments.Netns.
    belongs_to :network_parent, __MODULE__
    has_many :network_children, __MODULE__, foreign_key: :network_parent_id

    # Read and written through `Homelab.Deployments.Environment` only, which decrypts them.
    # It uses a loaded list as it is, so nothing that goes on to write them preloads it.
    has_many :env_vars, Homelab.Deployments.EnvVar

    has_many :domains, Homelab.Networking.Domain
    has_many :dns_records, Homelab.Networking.DnsRecord
    has_many :backup_jobs, Homelab.Backups.BackupJob

    timestamps()
  end

  @required_fields ~w(tenant_id app_template_id)a
  @optional_fields ~w(status external_id domain image_override ports_override
                      volumes_override exposure_mode_override resource_limits_override
                      health_check_override restart_policy_override replicas_override
                      command_override entrypoint_override network_aliases_override
                      capabilities_add_override capabilities_drop_override
                      devices_override sysctls_override
                      proxy_options routed_port extra_routes additional_domains tcp_routes
                      internal_dns_only network_parent_id
                      netns_parent_external_id
                      computed_spec last_reconciled_at error_message)a

  def changeset(deployment, attrs) do
    deployment
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:exposure_mode_override, @exposure_modes)
    |> normalize_domain()
    |> validate_domain()
    |> validate_number(:routed_port, greater_than: 0, less_than: 65_536)
    |> normalize_image_override()
    |> validate_image_override()
    |> validate_inclusion(:restart_policy_override, @restart_policies)
    |> validate_replicas()
    |> validate_extra_routes()
    |> validate_proxy_options()
    |> normalize_additional_domains()
    |> validate_additional_domains()
    |> validate_duplicate_primary()
    |> normalize_tcp_routes()
    |> validate_tcp_routes()
    |> validate_tcp_route_exposure()
    |> validate_tcp_route_hosts()
    |> VolumeSpec.validate_changeset(:volumes_override)
    |> GpuSpec.validate_changeset(:resource_limits_override)
    |> RuntimeSpec.validate_capabilities(:capabilities_add_override)
    |> RuntimeSpec.validate_capabilities(:capabilities_drop_override, allow_all: true)
    |> RuntimeSpec.validate_devices(:devices_override)
    |> RuntimeSpec.validate_sysctls(:sysctls_override)
    |> Netns.validate_changeset()
    |> foreign_key_constraint(:tenant_id)
    |> foreign_key_constraint(:app_template_id)
    |> foreign_key_constraint(:network_parent_id)
    |> unique_constraint([:tenant_id, :app_template_id])
    |> clear_stop_reason()
    |> stamp_status_change()
  end

  @doc """
  Stops the deployment for `reason`: no container, status `:stopped`, and the reason
  recorded. See the `:stop_reason` field.
  """
  def stop_changeset(deployment, reason) when reason in @stop_reasons do
    deployment
    |> change(status: :stopped, external_id: nil, stop_reason: reason)
    |> stamp_status_change()
  end

  @doc "The time `status_changed_at` records, at the column's precision."
  def status_clock, do: DateTime.utc_now(:second)

  defp stamp_status_change(changeset) do
    cond do
      not changed?(changeset, :status) ->
        changeset

      changeset.data.__meta__.state == :built ->
        put_change(changeset, :status_changed_at, status_clock())

      true ->
        changeset
        |> put_change(:status_changed_at, status_clock())
        |> put_change(:status_changed_from, changeset.data.status)
    end
  end

  @doc "True when the operator stopped this deployment and nothing has started it since."
  def operator_stopped?(%__MODULE__{stop_reason: :operator}), do: true
  def operator_stopped?(%__MODULE__{}), do: false

  @doc "True when this netns child was stopped by its donor's stop and nothing has started it since."
  def donor_stopped?(%__MODULE__{stop_reason: :donor_stopped}), do: true
  def donor_stopped?(%__MODULE__{}), do: false

  # A stop reason describes a deployment that is stopped with no container, so a write
  # that leaves it in another status or names a container ends it.
  defp clear_stop_reason(changeset) do
    if get_field(changeset, :status) == :stopped and is_nil(get_field(changeset, :external_id)),
      do: changeset,
      else: put_change(changeset, :stop_reason, nil)
  end

  # `backend_scheme` decides whether Traefik dials the container over TLS. An unrecognised
  # value there does not fail here -- `SpecBuilder.backend_scheme/1` matches on "https" and
  # treats everything else as plaintext, so a typo ("HTTPS", "ssl") silently produces the
  # exact 400 the setting exists to fix, and the settings page shows it as saved. The form
  # only ever posts the two, so anything else arrived from the API or a hand-written
  # payload; reject it where the operator can still see why.
  defp validate_proxy_options(changeset) do
    case get_change(changeset, :proxy_options) do
      %{"backend_scheme" => scheme} when scheme not in ["http", "https"] ->
        add_error(changeset, :proxy_options, "backend_scheme must be \"http\" or \"https\"")

      _ ->
        changeset
    end
  end

  # "" is what an emptied form field posts, and it is NOT a value -- it means "go back to
  # the catalog default". Storing it would make `effective_image/1` hand the daemon a blank
  # image, so collapse it to nil, the same way a cleared ports editor means inherit.
  defp normalize_image_override(changeset) do
    case get_change(changeset, :image_override) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> put_change(changeset, :image_override, nil)
          trimmed -> put_change(changeset, :image_override, trimmed)
        end

      _ ->
        changeset
    end
  end

  # A malformed image ref does not fail here -- it fails four layers away, as a pull
  # error inside a release step, reported as a failed deployment. The operator who typed
  # it is long gone by then. Reject it in the form instead.
  defp validate_image_override(changeset) do
    case get_change(changeset, :image_override) do
      nil ->
        changeset

      ref ->
        case Homelab.Catalog.ImageRef.parse(ref) do
          {:ok, _parsed} ->
            changeset

          {:error, :invalid} ->
            add_error(changeset, :image_override, "is not a valid image reference")
        end
    end
  end

  # Scaling past one task is a Swarm capability, and an operator asking for it on Docker
  # Engine is asking for something that cannot happen. Silently running one container
  # anyway would present as "I set 3 replicas and only one is serving" -- so say no here,
  # where the number was typed, rather than dropping it inside the driver.
  #
  # Host ports and host networking are exclusive with replicas for a different reason:
  # every task would bind the same port on the same host and all but one would fail to
  # start, which Swarm reports as a task that keeps restarting rather than as a conflict.
  defp validate_replicas(changeset) do
    changeset
    |> validate_number(:replicas_override, greater_than_or_equal_to: 1)
    |> then(fn cs ->
      case get_field(cs, :replicas_override) do
        n when is_integer(n) and n > 1 -> validate_scalable(cs, n)
        _ -> cs
      end
    end)
  end

  defp validate_scalable(changeset, _replicas) do
    # The EFFECTIVE exposure, not the raw override. Adoption writes exposure onto the
    # TEMPLATE and leaves the override nil, so reading the override alone made this guard
    # blind for precisely the deployments most likely to be host-mode — and the failure it
    # exists to prevent (every task binding the same host port, all but one restart-
    # looping) is reported by Swarm as a flapping task, not as a conflict.
    exposure = Netns.effective_exposure_for_changeset(changeset)

    cond do
      Homelab.Config.orchestrator() == Homelab.Orchestrators.DockerEngine ->
        add_error(changeset, :replicas_override, "requires Docker Swarm")

      exposure in ["host", "host_network"] ->
        add_error(
          changeset,
          :replicas_override,
          "cannot be used with host ports or host networking"
        )

      # A TCP load balancer round-robins CONNECTIONS, and there is no TCP equivalent of
      # the sticky cookie that keeps an HTTP session on one task. Scaling a TCP-routed
      # workload therefore spreads a client's connections across replicas that do not
      # share state -- for the datastores this routing exists to reach, that is a pool
      # pointing at several independent databases.
      get_field(changeset, :tcp_routes) not in [nil, []] ->
        add_error(
          changeset,
          :replicas_override,
          "cannot be used with TCP routes: connections would be balanced across replicas " <>
            "with no way to keep a client on one"
        )

      true ->
        changeset
    end
  end

  @doc "All valid restart-policy values (strings)."
  def restart_policies, do: @restart_policies

  # An extra route becomes a Traefik router rule and a load-balancer port. A malformed
  # one does not fail loudly -- Traefik silently declines to route it, and the app looks
  # broken in a browser with nothing in the logs. So reject it here, where the operator
  # is still looking at the form.
  defp validate_extra_routes(changeset) do
    case get_change(changeset, :extra_routes) do
      nil ->
        changeset

      routes when is_list(routes) ->
        Enum.reduce(routes, changeset, fn route, acc ->
          cond do
            not valid_path_prefix?(route["path_prefix"]) ->
              add_error(
                acc,
                :extra_routes,
                "path must start with / (got #{inspect(route["path_prefix"])})"
              )

            not valid_port?(route["port"]) ->
              add_error(
                acc,
                :extra_routes,
                "port must be 1-65535 (got #{inspect(route["port"])})"
              )

            true ->
              acc
          end
        end)

      _ ->
        add_error(changeset, :extra_routes, "must be a list")
    end
  end

  defp valid_path_prefix?(path) when is_binary(path),
    do: String.starts_with?(path, "/") and String.trim(path) != "/"

  defp valid_path_prefix?(_path), do: false

  defp valid_port?(port) when is_integer(port), do: port > 0 and port < 65_536
  defp valid_port?(_port), do: false

  # The primary domain is interpolated straight into a Traefik `Host(...)` rule and
  # handed to Let's Encrypt as an ACME identifier, and until now it was cast as a bare
  # string with nothing checking it -- so whatever was typed became a router rule.
  #
  # Normalizing first is what makes the validation below fair: a host pasted out of a
  # browser bar (`https://matrix.example.com/`) is a hostname an operator has every
  # reason to expect to work, and rejecting it for punctuation they cannot see is worse
  # than accepting it. What is STORED is the canonical form, so the label the driver
  # emits and the identifier ACME orders are the same string.
  defp normalize_domain(changeset) do
    case get_change(changeset, :domain) do
      value when is_binary(value) -> put_change(changeset, :domain, Hostname.normalize(value))
      _ -> changeset
    end
  end

  # `communication.ventures,matrix.communication.ventures` is the value that made this
  # necessary. It reached the driver whole, became one router whose rule was
  # ``Host(`communication.ventures,matrix.communication.ventures`)``, and cost an ACME
  # order rejected for an identifier that cannot exist -- while the app simply never came
  # up on either name. Traefik reports that once, at startup, as a rule it declined to
  # build; nothing surfaces it to the operator who typed it.
  #
  # A multi-host value is called out BY NAME rather than folded into a generic format
  # error, because the operator's intent was correct and only the field was wrong: they
  # have two hostnames and want both routed. The message names the field that takes the
  # rest, so the fix is a step rather than a guess. The forms split such a value before
  # it ever gets here (see `Hostname.split_primary/1`); this is the backstop for the API
  # and for anything that writes a changeset directly.
  #
  # Scoped to `get_change/2`, NOT `get_field/2`. A validation that reads the persisted
  # value runs on every update, including the overwhelming majority that never mention
  # the field -- so a row stored before this validation existed (a single-label
  # `nextcloud`, an underscore host, an IDN) would become permanently un-updatable, and
  # the paths that would break are the hot ones: `update_deployment/2` setting
  # `status: :pending` on redeploy, the container and reclaim steps, storage. A legacy
  # value stays readable and deployable until someone edits the field; validating what
  # is being WRITTEN is the whole job, and it is how `normalize_domain/1` above already
  # scopes itself.
  #
  # `nil` covers both "not changed" and "explicitly cleared", and neither needs checking:
  # a deployment without a domain is simply not routed.
  defp validate_domain(changeset) do
    case get_change(changeset, :domain) do
      nil ->
        changeset

      domain when is_binary(domain) ->
        cond do
          Hostname.valid?(domain) ->
            changeset

          Hostname.multi_host?(domain) ->
            add_error(
              changeset,
              :domain,
              "must be a single hostname -- list the rest under additional domains"
            )

          true ->
            add_error(changeset, :domain, "is not a valid hostname")
        end

      _ ->
        add_error(changeset, :domain, "is not a valid hostname")
    end
  end

  # Aliases are canonicalized on write for the same reason the primary domain is: the
  # stored string is what becomes a router name (`sanitize_domain/1`) and an ACME
  # identifier, and two spellings of one host would otherwise be two routers racing for
  # one certificate. Runs BEFORE validation so the check below sees what will be stored.
  #
  # A host that normalizes to nothing is left as-is rather than nulled -- validation is
  # about to reject it, and it should name what the operator typed.
  defp normalize_additional_domains(changeset) do
    case get_change(changeset, :additional_domains) do
      domains when is_list(domains) ->
        put_change(changeset, :additional_domains, Enum.map(domains, &normalize_domain_entry/1))

      _ ->
        changeset
    end
  end

  defp normalize_domain_entry(%{"host" => host} = entry) when is_binary(host) do
    case Hostname.normalize(host) do
      nil -> entry
      normalized -> Map.put(entry, "host", normalized)
    end
  end

  defp normalize_domain_entry(entry), do: entry

  # An additional domain becomes its own Traefik router. A malformed one fails the same
  # silent way an extra route does -- Traefik declines it and the second hostname 404s
  # with nothing in the logs -- so reject it here, at the form. Only `host` is required;
  # `path_prefix` (scope the host to a path) and `port` (a distinct backend) are optional.
  defp validate_additional_domains(changeset) do
    case get_change(changeset, :additional_domains) do
      nil ->
        changeset

      domains when is_list(domains) ->
        Enum.reduce(domains, changeset, fn entry, acc ->
          cond do
            not valid_host?(entry["host"]) ->
              add_error(
                acc,
                :additional_domains,
                "host is required and must be a domain (got #{inspect(entry["host"])})"
              )

            not optional_path_prefix?(entry["path_prefix"]) ->
              add_error(
                acc,
                :additional_domains,
                "path must start with / (got #{inspect(entry["path_prefix"])})"
              )

            not optional_port?(entry["port"]) ->
              add_error(
                acc,
                :additional_domains,
                "port must be 1-65535 (got #{inspect(entry["port"])})"
              )

            true ->
              acc
          end
        end)

      _ ->
        add_error(changeset, :additional_domains, "must be a list")
    end
  end

  # Through the same module the primary domain goes through, so "what is a hostname" has
  # exactly one answer. The hand-rolled check this replaced excluded spaces and slashes
  # but not COMMAS -- which is to say an alias row could carry the very multi-host value
  # the primary field is now guarded against, and land the same unbuildable rule one
  # router over.
  defp valid_host?(host), do: Hostname.valid?(host)

  # A bare alias naming the deployment's own domain is not a second host -- it is the
  # SAME router. `additional_router_name/2` derives a router name from the host, so an
  # unscoped duplicate produces the base router's own name and its labels overwrite the
  # base's in the merged map. That is silent and it is not harmless: an alias carrying a
  # `port` rewrites `traefik.http.services.<base>.loadbalancer.server.port`, so the
  # PRIMARY route quietly starts serving a different backend than `routed_port` says.
  #
  # Its OWN validation, reading `get_field/2` for both sides, because the collision is a
  # relationship between two fields and either one moving can create it. Checking it
  # inside `validate_additional_domains/1` -- which only runs when the alias list itself
  # changed -- guarded exactly one direction: renaming the DOMAIN onto an existing alias
  # walked straight past it, and so did the settings form resubmitting an unchanged alias
  # list (a no-op change, so `get_change/2` is nil).
  #
  # Gated on either field having a change, never on the persisted pair alone. A row that
  # already holds this collision must not become un-updatable for unrelated reasons --
  # the same rule `validate_domain/1` follows, and for the same reason.
  defp validate_duplicate_primary(changeset) do
    if is_nil(get_change(changeset, :domain)) and
         is_nil(get_change(changeset, :additional_domains)) do
      changeset
    else
      primary = Hostname.normalize(get_field(changeset, :domain))

      changeset
      |> get_field(:additional_domains)
      |> List.wrap()
      |> Enum.reduce(changeset, fn entry, acc ->
        if duplicates_primary?(entry, primary) do
          add_error(
            acc,
            :additional_domains,
            "#{entry["host"]} is already this deployment's domain"
          )
        else
          acc
        end
      end)
    end
  end

  defp normalize_tcp_routes(changeset) do
    case get_change(changeset, :tcp_routes) do
      routes when is_list(routes) ->
        put_change(changeset, :tcp_routes, Enum.map(routes, &normalize_domain_entry/1))

      _ ->
        changeset
    end
  end

  # A TCP route reaches a database, so a malformed one fails in a way nobody reads as a
  # routing problem: Traefik declines the router, the name resolves to the proxy anyway,
  # and the client reports a connection error from a hostname that looks configured.
  defp validate_tcp_routes(changeset) do
    case get_change(changeset, :tcp_routes) do
      nil ->
        changeset

      routes when is_list(routes) ->
        Enum.reduce(routes, changeset, &validate_tcp_route/2)

      _ ->
        add_error(changeset, :tcp_routes, "must be a list")
    end
  end

  defp validate_tcp_route(route, changeset) do
    cond do
      not is_binary(route["host"]) or Hostname.normalize(route["host"]) in [nil, ""] ->
        add_error(changeset, :tcp_routes, "host is required (got #{inspect(route["host"])})")

      not valid_port?(route["port"]) ->
        add_error(changeset, :tcp_routes, "port must be 1-65535 (got #{inspect(route["port"])})")

      not optional_source_range?(route["source_range"]) ->
        add_error(
          changeset,
          :tcp_routes,
          "source_range must be comma-separated CIDRs (got #{inspect(route["source_range"])})"
        )

      true ->
        changeset
    end
  end

  # Absent is allowed here and required later: `validate_tcp_route_exposure/1` is what
  # demands a range on a `:private` deployment, because that is the exposure whose whole
  # meaning is "LAN only".
  defp optional_source_range?(range) when range in [nil, ""], do: true

  defp optional_source_range?(range) when is_binary(range) do
    ranges = String.split(range, ",", trim: true)

    ranges != [] and Enum.all?(ranges, &valid_cidr?/1)
  end

  defp optional_source_range?(_range), do: false

  defp valid_cidr?(cidr) do
    case cidr |> String.trim() |> String.split("/") do
      [address, bits] ->
        case {:inet.parse_address(String.to_charlist(address)), Integer.parse(bits)} do
          {{:ok, {_, _, _, _}}, {mask, ""}} -> mask in 0..32
          {{:ok, _v6}, {mask, ""}} -> mask in 0..128
          _ -> false
        end

      _ ->
        false
    end
  end

  # Exposure and TCP routes are a two-field relationship, so this reads both through
  # `get_field/2` and runs whenever EITHER changes. Scoping it to `get_change(:tcp_routes)`
  # would guard one direction only: flipping `exposure_mode_override` to `sso_protected`
  # on a deployment that already holds TCP routes never mentions the routes at all, and
  # the result would be a database published under a name that looks SSO-guarded and is
  # not.
  #
  # `effective_exposure/1` reads `app_template.exposure_mode`, which is not in the
  # changeset, so an unloaded template means this cannot decide and does not guess.
  defp validate_tcp_route_exposure(changeset) do
    routes = changeset |> get_field(:tcp_routes) |> List.wrap()

    cond do
      routes == [] ->
        changeset

      is_nil(get_change(changeset, :tcp_routes)) and
          is_nil(get_change(changeset, :exposure_mode_override)) ->
        changeset

      true ->
        validate_routes_against_exposure(changeset, routes)
    end
  end

  defp validate_routes_against_exposure(changeset, routes) do
    case Netns.effective_exposure_for_changeset(changeset) do
      "sso_protected" ->
        add_error(
          changeset,
          :tcp_routes,
          "cannot be used on an SSO-protected deployment: Traefik applies forwardAuth per " <>
            "HTTP router, and a TCP router carries no auth middleware, so this route would " <>
            "reach the container with no login"
        )

      "host_network" ->
        add_error(
          changeset,
          :tcp_routes,
          "cannot be used with host networking: the container has no address on any " <>
            "network for Traefik to forward to"
        )

      "private" ->
        validate_private_source_ranges(changeset, routes)

      _ ->
        changeset
    end
  end

  # A `:private` HTTP route falls back to an RFC1918 default. That default is not safe on
  # a TCP route: a connection arriving through Traefik's published host port can present
  # as the Docker bridge gateway (172.17.0.1 / 172.31.0.1 -- inside 172.16/12), which
  # would make the allowlist match every client on the internet. TCP `ipAllowList` also
  # sees only the socket peer; there is no XFF to look past. So the ranges are named
  # explicitly or the route is refused.
  defp validate_private_source_ranges(changeset, routes) do
    if Enum.any?(routes, &(&1["source_range"] in [nil, ""])) do
      add_error(
        changeset,
        :tcp_routes,
        "source_range is required on a private deployment: a TCP route sees only the " <>
          "connecting socket's address, and the default private ranges match Docker's " <>
          "own bridge gateway"
      )
    else
      changeset
    end
  end

  # A TCP router's `HostSNI` outranks every HTTP router for the same name on a shared
  # entrypoint, so a host claimed by both does not serve both -- the website silently
  # becomes a database port. Checked against this deployment's own HTTP hostnames; the
  # cross-deployment case needs a query and lives in `Deployments.validate_tcp_conflicts/1`.
  defp validate_tcp_route_hosts(changeset) do
    routes = changeset |> get_field(:tcp_routes) |> List.wrap()

    if routes == [] or not touches_hosts?(changeset) do
      changeset
    else
      http_hosts = http_hostnames(changeset)

      routes
      |> Enum.map(&Hostname.normalize(&1["host"]))
      |> Enum.reduce({changeset, MapSet.new()}, &check_tcp_host(&1, &2, http_hosts))
      |> elem(0)
    end
  end

  defp touches_hosts?(changeset) do
    not (is_nil(get_change(changeset, :tcp_routes)) and
           is_nil(get_change(changeset, :domain)) and
           is_nil(get_change(changeset, :additional_domains)))
  end

  defp check_tcp_host(nil, acc, _http_hosts), do: acc

  defp check_tcp_host(host, {changeset, seen}, http_hosts) do
    cond do
      MapSet.member?(seen, host) ->
        {add_error(changeset, :tcp_routes, "#{host} is listed twice"), seen}

      MapSet.member?(http_hosts, host) ->
        {add_error(changeset, :tcp_routes, "#{host} is already an HTTP route on this deployment"),
         MapSet.put(seen, host)}

      true ->
        {changeset, MapSet.put(seen, host)}
    end
  end

  defp http_hostnames(changeset) do
    aliases =
      changeset
      |> get_field(:additional_domains)
      |> List.wrap()
      |> Enum.map(&Hostname.normalize(&1["host"]))

    [Hostname.normalize(get_field(changeset, :domain)) | aliases]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> MapSet.new()
  end

  # A path-scoped duplicate is fine and stays allowed: it gets a name including the path,
  # so it is a genuinely distinct router (the same shape an extra path route takes).
  defp duplicates_primary?(entry, primary) when is_binary(primary) do
    blank?(entry["path_prefix"]) and Hostname.normalize(entry["host"]) == primary
  end

  defp duplicates_primary?(_entry, _primary), do: false

  defp blank?(value), do: value in [nil, ""]

  # path_prefix and port are optional on an additional domain -- absent means "the whole
  # host to the routed port". A PRESENT value still has to be well-formed.
  defp optional_path_prefix?(path) when path in [nil, ""], do: true
  defp optional_path_prefix?(path), do: valid_path_prefix?(path)

  defp optional_port?(port) when port in [nil, ""], do: true
  defp optional_port?(port), do: valid_port?(port)

  @doc "All valid exposure-mode override values (strings)."
  def exposure_modes, do: @exposure_modes

  def status_changeset(deployment, status, opts \\ []) do
    attrs = %{status: status}

    attrs =
      if error = Keyword.get(opts, :error), do: Map.put(attrs, :error_message, error), else: attrs

    attrs =
      if ext_id = Keyword.get(opts, :external_id),
        do: Map.put(attrs, :external_id, ext_id),
        else: attrs

    deployment
    |> cast(attrs, [:status, :error_message, :external_id])
    |> validate_inclusion(:status, @statuses)
    |> clear_stop_reason()
    |> stamp_status_change()
  end

  def reconciled_changeset(deployment) do
    deployment
    |> cast(%{last_reconciled_at: DateTime.utc_now()}, [:last_reconciled_at])
  end
end
