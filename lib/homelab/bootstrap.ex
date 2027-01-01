defmodule Homelab.Bootstrap do
  @moduledoc """
  Self-bootstrapping infrastructure provisioner.

  When the app has no `DATABASE_URL`, it runs its own Postgres through the host's
  Docker socket, and this module ensures that Postgres is running before the Repo
  starts. When the database is configured (`DATABASE_URL`, development, test), it's a
  no-op.
  """

  require Logger

  alias Homelab.Backups.Instance.Interrupted
  alias Homelab.Crypto.KeyCheck
  alias Homelab.Docker.{Client, HostRoutes}

  # Names are prefixed `homelab-iab-` so this app's self-provisioned Postgres
  # never collides with an unrelated `homelab-postgres` container that may
  # already exist on the host (e.g. a shared database in another compose stack).
  @postgres_container "homelab-iab-postgres"
  @postgres_volume "homelab-iab-postgres-data"
  @secrets_volume "homelab-iab-secrets"
  # Namespaced `homelab-iab-` like the plane's other resources: a bare
  # `homelab-internal` would collide with a network an existing stack may already
  # own — and this module both CREATES and (via build_from_scratch) removes it.
  @network "homelab-iab-internal"
  # The app DB runs TimescaleDB (PostgreSQL 17 + the timescaledb extension) so the
  # `metric_samples` time-series table can be a hypertable. The migration falls back
  # to a plain BRIN-indexed table when the extension is absent, so this is an
  # optimization rather than a hard requirement.
  @postgres_image "timescale/timescaledb:2.17.2-pg17"
  @postgres_image_repo "timescale/timescaledb"
  @postgres_image_tag "2.17.2-pg17"
  @postgres_user "homelab"
  @postgres_db "homelab_prod"
  # Dedicated Postgres instance for Oban, isolated from the app DB. It holds no
  # time-series data, so it stays on stock Postgres.
  @oban_postgres_container "homelab-iab-oban-postgres"
  @oban_postgres_volume "homelab-iab-oban-postgres-data"
  @oban_postgres_db "homelab_oban_prod"
  @oban_postgres_image "postgres:17-alpine"
  @oban_postgres_image_repo "postgres"
  @oban_postgres_image_tag "17-alpine"
  @default_secrets_path "/run/secrets"
  @password_file "pg_password"
  @max_wait_attempts 30
  @wait_interval_ms 1_000

  @doc """
  Ensures infrastructure is ready. Called before the Repo starts.

  Returns `:ok` when the app uses a database it was given (`DATABASE_URL` set, or
  dev/test) or when infrastructure has been provisioned successfully.
  """
  def ensure_infrastructure do
    if provisions_database?() do
      Logger.info("Bootstrap: provisioning infrastructure...")

      with :ok <- ensure_network(),
           :ok <- connect_self_to_network(),
           :ok <- ensure_volumes(),
           {:ok, password} <- ensure_password(),
           :ok <- ensure_postgres(password),
           :ok <- wait_for_postgres(),
           :ok <- wait_for_tcp_connection(),
           :ok <- configure_repo(password),
           :ok <- ensure_oban_postgres(password),
           :ok <- wait_for_oban_postgres(),
           :ok <- configure_oban_repo(password) do
        Logger.info("Bootstrap: infrastructure ready")
        :ok
      else
        {:error, reason} ->
          Logger.error("Bootstrap failed: #{inspect(reason)}")
          {:error, reason}
      end
    else
      :ok
    end
  end

  @doc """
  Checks the encryption key, runs Ecto migrations on both repos, then the seed. Called
  after the Repos are started. Returns what `maybe_seed_from_env/0` returns.

  Before that, a restore of HIAB that was cut off is settled
  (`Homelab.Backups.Instance.Interrupted.settle!/0`), whose locks everything here would
  wait for, and which raises on a database that is only half restored.

  The check comes before the rest because migrations and the seed encrypt with that key.
  A key that is missing or is not the database's (`Homelab.Crypto.KeyCheck`), and a
  migration that fails, each raise a `RuntimeError`, so the boot stops there.

  A helper container that read the host's routes when HIAB was killed is removed as well
  (`Homelab.Docker.HostRoutes.remove_left/0`).
  """
  @spec run_migrations() :: :ok | {:error, term()}
  def run_migrations do
    :ok = Interrupted.settle!()
    :ok = KeyCheck.verify!()

    Logger.info("Bootstrap: running migrations...")

    migrate!(Homelab.Repo)
    migrate!(Homelab.ObanRepo)

    :ok = KeyCheck.record!()
    :ok = HostRoutes.remove_left()

    maybe_seed_from_env()
  end

  defp migrate!(repo) do
    Ecto.Migrator.run(repo, Ecto.Migrator.migrations_path(repo), :up, all: true, log: :info)
  rescue
    error ->
      reraise RuntimeError,
              [
                message: """
                Migrating #{inspect(repo)} failed: #{Exception.message(error)}

                The database is not at the schema this version of the app needs, and \
                running on it would fail in ways that are harder to trace, so the app \
                stops here. Fix the cause above, or restore the database from a backup, \
                then start the app again.
                """
              ],
              __STACKTRACE__
  end

  # Each variable the seed reads, the setting it writes, and the `Settings.set/3` options.
  # Only a variable that is set and not blank is written: it is the operator's choice, and
  # it is written on every boot until setup is finished.
  @seed_pairs [
    {"HOMELAB_INSTANCE_NAME", "instance_name", []},
    {"HOMELAB_BASE_DOMAIN", "base_domain", []},
    {"HOMELAB_OIDC_ISSUER", "oidc_issuer", []},
    {"HOMELAB_OIDC_CLIENT_ID", "oidc_client_id", []},
    {"HOMELAB_OIDC_CLIENT_SECRET", "oidc_client_secret", [encrypt: true]},
    {"HOMELAB_ORCHESTRATOR", "orchestrator", []},
    {"HOMELAB_GATEWAY", "gateway", []},
    {"HOMELAB_NETWORK_RANGE", "network_range", []}
  ]

  @doc """
  Seeds system settings and a default tenant from environment variables.
  Only runs when `HOMELAB_SEED_SETUP=true` is set and setup hasn't been
  completed yet. Used to skip the setup wizard during development.

  Every write either lands or ends the seed with an error naming it:
  `{:not_seeded, setting_key, env_key, reason}` for a setting (an `HOMELAB_ORCHESTRATOR`
  that names no driver is `reason` `{:unknown_orchestrator, id, valid_ids}`),
  `{:default_space_not_created, reason}` and `{:setup_not_marked_complete, reason}`.
  """
  @spec maybe_seed_from_env() :: :ok | {:error, term()}
  def maybe_seed_from_env do
    if System.get_env("HOMELAB_SEED_SETUP") == "true" and
         not Homelab.Settings.setup_completed?() do
      Logger.info("Bootstrap: seeding setup from environment variables...")

      with :ok <- seed_settings(),
           :ok <- seed_default_tenant() do
        maybe_mark_setup_completed()
      end
    else
      :ok
    end
  end

  defp seed_settings do
    Enum.reduce_while(seed_pairs(), :ok, fn {env_key, setting_key, opts}, :ok ->
      case seed_from(env_key, setting_key, opts) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:not_seeded, setting_key, env_key, reason}}}
      end
    end)
  end

  # Once HIAB signs people in at the provider that setup installed or linked, the client is
  # the one HIAB made there, and the environment's is for some other place.
  defp seed_pairs do
    if Homelab.SignInProvider.active?(Homelab.SignInProvider.current()) do
      Logger.info("Bootstrap: HOMELAB_OIDC_* is not used; HIAB signs in at its own provider")
      Enum.reject(@seed_pairs, fn {_env, key, _opts} -> String.starts_with?(key, "oidc_") end)
    else
      @seed_pairs
    end
  end

  defp seed_from(env_key, setting_key, opts) do
    case env_value(env_key) do
      nil -> :ok
      value -> seed_setting(setting_key, value, opts)
    end
  end

  defp seed_setting("orchestrator", value, _opts) do
    with {:ok, _module} <- Homelab.Config.put_orchestrator(value), do: :ok
  end

  # A range has to be checked against the host before it is saved, which
  # `Homelab.Deployments.NetworkRange.settle/1` does while none is.
  defp seed_setting("network_range" = key, value, _opts) do
    if Homelab.Settings.get(key) == String.trim(value),
      do: :ok,
      else: Homelab.Settings.delete(key)
  end

  defp seed_setting(key, value, opts) do
    with {:ok, _setting} <- Homelab.Settings.set(key, value, opts), do: :ok
  end

  # Only mark setup complete if OIDC actually got configured. Marking it
  # complete without an issuer/client_id turns on auth enforcement with
  # nowhere to send the user: / -> /auth/oidc -> /setup -> / forever. Leaving
  # it incomplete lets the setup wizard (or break-glass) resolve it instead.
  defp maybe_mark_setup_completed do
    if oidc_configured?() do
      case Homelab.Settings.mark_setup_completed() do
        {:ok, _setting} ->
          Logger.info("Bootstrap: setup seeded and marked complete")
          :ok

        {:error, reason} ->
          {:error, {:setup_not_marked_complete, reason}}
      end
    else
      Logger.warning(
        "Bootstrap: OIDC issuer, client ID or client secret not provided — leaving setup incomplete so the wizard runs (set HOMELAB_OIDC_ISSUER, HOMELAB_OIDC_CLIENT_ID and HOMELAB_OIDC_CLIENT_SECRET, or use break-glass)."
      )

      :ok
    end
  end

  # An environment variable's value, or nil when it is unset or blank.
  defp env_value(env_key) do
    value = System.get_env(env_key, "")
    if String.trim(value) != "", do: value
  end

  @doc """
  Makes sure the orchestrator on record names a driver.

  With none recorded, the daemon's answer is recorded. The orchestrator used to be
  pinned in the application env, which `Config` reads BEFORE Settings — so an instance
  can have run on Swarm its whole life with nothing written down. Now that the pin is
  gone (it made the Settings control a no-op, and left no way off Swarm), such an
  instance would fall back to whatever the default is and quietly disown its running
  Swarm services. So derive the current reality from the daemon and persist it, once.
  An existing selection that names a driver — including one the operator just changed —
  is never touched.

  A recorded id that names no driver is replaced by a set `HOMELAB_ORCHESTRATOR` that
  names one, whether or not setup is finished, and by nothing else: which one the host
  should run is the operator's call, and the daemon's answer is not it.

  Errors, each recording nothing:
    * `{:daemon_unanswered, reason}` — none recorded and the daemon cannot be asked; a
      guess written here would be read as the operator's choice from then on.
    * `{:unknown_recorded, id, valid_ids}` — the recorded id names no driver and
      `HOMELAB_ORCHESTRATOR` is unset.
    * `{:unknown_env, recorded_id, env_value, valid_ids}` — neither names a driver.
    * `{:not_recorded, reason}` — the database refused the write.
  """
  @spec backfill_orchestrator() :: :ok | {:error, term()}
  def backfill_orchestrator do
    case Homelab.Settings.get("orchestrator") do
      recorded when recorded in [nil, ""] ->
        case Homelab.Config.orchestrator_on_daemon() do
          {:ok, module} -> record_orchestrator(module.driver_id())
          {:error, reason} -> {:error, {:daemon_unanswered, reason}}
        end

      recorded ->
        case Homelab.Config.orchestrator_by_id(recorded) do
          {:ok, _module} -> :ok
          {:error, {:unknown_orchestrator, ^recorded, valid}} -> replace_unknown(recorded, valid)
        end
    end
  end

  defp record_orchestrator(driver_id) do
    Logger.info(
      "Bootstrap: no orchestrator recorded; adopting #{driver_id} from the daemon's swarm state"
    )

    case Homelab.Settings.set("orchestrator", driver_id) do
      {:ok, _setting} -> :ok
      {:error, reason} -> {:error, {:not_recorded, reason}}
    end
  end

  defp replace_unknown(recorded, valid) do
    case env_value("HOMELAB_ORCHESTRATOR") do
      nil ->
        {:error, {:unknown_recorded, recorded, valid}}

      value ->
        case Homelab.Config.put_orchestrator(value) do
          {:ok, _module} ->
            Logger.info(
              "Bootstrap: the recorded orchestrator #{inspect(recorded)} names no driver; " <>
                "recorded #{value} from HOMELAB_ORCHESTRATOR"
            )

            :ok

          {:error, {:unknown_orchestrator, ^value, valid}} ->
            {:error, {:unknown_env, recorded, value, valid}}

          {:error, reason} ->
            {:error, {:not_recorded, reason}}
        end
    end
  end

  defp oidc_configured? do
    present? = fn key -> Homelab.Settings.get(key) not in [nil, ""] end
    Enum.all?(~w(oidc_issuer oidc_client_id oidc_client_secret), present?)
  end

  defp seed_default_tenant do
    alias Homelab.Tenants

    case Tenants.get_tenant_by_slug("development") do
      {:ok, _tenant} ->
        :ok

      {:error, _} ->
        case Tenants.create_tenant(%{name: "Development", slug: "development"}) do
          {:ok, _} ->
            Logger.info("Bootstrap: created default 'Development' tenant")
            :ok

          {:error, reason} ->
            {:error, {:default_space_not_created, reason}}
        end
    end
  end

  @doc "The volume the database HIAB runs is in."
  def postgres_volume, do: @postgres_volume

  @doc "The volume HIAB's secrets are in."
  def secrets_volume, do: @secrets_volume

  @doc """
  Whether HIAB runs its own Postgres instead of using one the operator manages. Set by
  config/runtime.exs in production when DATABASE_URL is unset.
  """
  def provisions_database? do
    Application.get_env(:homelab, :provision_database, false)
  end

  # Overridable in tests to avoid real sleeps / DNS. Defaults preserve prod behavior.
  defp wait_opts do
    Application.get_env(:homelab, :bootstrap_wait,
      attempts: @max_wait_attempts,
      interval_ms: @wait_interval_ms
    )
  end

  defp wait_attempts, do: Keyword.get(wait_opts(), :attempts, @max_wait_attempts)
  defp wait_interval_ms, do: Keyword.get(wait_opts(), :interval_ms, @wait_interval_ms)

  defp tcp_target do
    Application.get_env(:homelab, :bootstrap_tcp_target, {~c"#{@postgres_container}", 5432})
  end

  # Runs before the Repo starts, so the orchestrator setting — a database read —
  # is not available here. `Homelab.Docker.Network` keys the driver off the
  # daemon's swarm state instead, which is precisely what makes it callable from
  # this far down in the boot sequence.
  defp ensure_network do
    Logger.info("Bootstrap: ensuring network #{@network}")

    case Homelab.Docker.Network.ensure(@network) do
      :ok -> :ok
      {:error, {:network_create_failed, reason}} -> {:error, {:network_failed, reason}}
      {:error, reason} -> {:error, {:network_check_failed, reason}}
    end
  end

  defp connect_self_to_network do
    container_id = Homelab.SelfContainer.id()

    if container_id do
      case Client.get("/networks/#{@network}") do
        {:ok, %{"Containers" => containers}} when is_map(containers) ->
          if Map.has_key?(containers, container_id) do
            Logger.info("Bootstrap: already connected to #{@network}")
            :ok
          else
            do_connect_to_network(container_id)
          end

        {:ok, _} ->
          do_connect_to_network(container_id)

        {:error, reason} ->
          Logger.warning("Bootstrap: could not check network membership: #{inspect(reason)}")
          :ok
      end
    else
      Logger.warning("Bootstrap: could not determine own container ID, skipping network join")
      :ok
    end
  end

  defp do_connect_to_network(container_id) do
    Logger.info("Bootstrap: connecting self to #{@network}")

    case Client.post("/networks/#{@network}/connect", %{"Container" => container_id}) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Bootstrap: failed to join network: #{inspect(reason)}")
        :ok
    end
  end

  defp wait_for_tcp_connection do
    Logger.info("Bootstrap: verifying TCP connection to Postgres...")
    do_wait_for_tcp(0)
  end

  defp do_wait_for_tcp(attempt) do
    if attempt >= wait_attempts() do
      {:error, :postgres_tcp_timeout}
    else
      {host, port} = tcp_target()

      case :gen_tcp.connect(host, port, [], 2_000) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          Logger.info("Bootstrap: TCP connection to Postgres confirmed")
          :ok

        {:error, _} ->
          Process.sleep(wait_interval_ms())
          do_wait_for_tcp(attempt + 1)
      end
    end
  end

  defp ensure_volumes do
    Enum.reduce_while([@postgres_volume, @secrets_volume], :ok, fn vol, :ok ->
      case ensure_volume(vol) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp ensure_volume(name) do
    case Client.get("/volumes/#{name}") do
      {:ok, _} ->
        :ok

      {:error, {:not_found, _}} ->
        Logger.info("Bootstrap: creating volume #{name}")

        case Client.post("/volumes/create", %{"Name" => name}) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:volume_failed, name, reason}}
        end

      {:error, reason} ->
        {:error, {:volume_check_failed, name, reason}}
    end
  end

  # `runtime.exs` and `Homelab.Backups.Keys` both honour HOMELAB_SECRETS_DIR. This used to
  # hardcode /run/secrets, so pointing that variable elsewhere moved secret_key_base but
  # left pg_password behind, splitting the instance's secrets across two directories.
  defp secrets_path, do: System.get_env("HOMELAB_SECRETS_DIR", @default_secrets_path)

  defp ensure_password do
    secrets_path = secrets_path()
    password_path = Path.join(secrets_path, @password_file)

    if File.exists?(password_path) do
      {:ok, String.trim(File.read!(password_path))}
    else
      password = generate_password(48)

      case File.mkdir_p(secrets_path) do
        :ok ->
          File.write!(password_path, password)
          {:ok, password}

        {:error, reason} ->
          raise """
          Could not persist the Postgres password to #{password_path} \
          (#{:file.format_error(reason)}).

          This password is generated once and is the only way back into the database
          it protects. Handing back one that was never written means the next restart
          generates a different password and #{@postgres_container} becomes unreachable,
          taking every deployment record with it. Mount the #{@secrets_volume} volume
          at #{secrets_path}, or set HOMELAB_SECRETS_DIR to a durable directory, and
          start again.
          """
      end
    end
  end

  defp ensure_postgres(password) do
    case Client.get("/containers/#{@postgres_container}/json") do
      {:ok, %{"State" => %{"Running" => true}}} ->
        Logger.info("Bootstrap: Postgres already running")
        :ok

      {:ok, %{"State" => %{"Running" => false}}} ->
        Logger.info("Bootstrap: starting existing Postgres container")

        case Client.post("/containers/#{@postgres_container}/start") do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:postgres_start_failed, reason}}
        end

      {:error, {:not_found, _}} ->
        create_postgres(password)

      {:error, reason} ->
        {:error, {:postgres_check_failed, reason}}
    end
  end

  # Marks a container as part of the plane itself. Deliberately NOT
  # `homelab.managed` — that label is an ownership claim the reconciler acts on,
  # and these containers have no deployment row for it to match, so it would sever
  # and then reap the app's own database. `homelab.system` only identifies.
  #
  # Without it these read as *unmanaged* on the Containers page, i.e. as foreign
  # containers holding ports and disk, which is the one thing they are not.
  defp system_labels(role) do
    %{
      Homelab.Infrastructure.system_label() => "true",
      "homelab.system.role" => role
    }
  end

  defp create_postgres(password) do
    with :ok <- pull(@postgres_image, @postgres_image_repo, @postgres_image_tag) do
      create_postgres_container(password)
    end
  end

  # The pull is a progress stream that can fail after the daemon has answered 200, so it
  # goes through `post_stream/2`, which reads the stream for that failure.
  defp pull(image, repo, tag) do
    Logger.info("Bootstrap: pulling #{image}...")

    case Client.post_stream("/images/create?fromImage=#{repo}&tag=#{tag}") do
      :ok -> :ok
      {:error, reason} -> {:error, {:pull_failed, image, reason}}
    end
  end

  defp create_postgres_container(password) do
    Logger.info("Bootstrap: creating Postgres container")

    body = %{
      "Image" => @postgres_image,
      # Load the extension library explicitly: the TimescaleDB entrypoint only
      # writes `shared_preload_libraries` on a fresh initdb, so a data volume
      # first created by stock Postgres would otherwise reject CREATE EXTENSION.
      "Cmd" => ["postgres", "-c", "shared_preload_libraries=timescaledb"],
      "Env" => [
        "POSTGRES_USER=#{@postgres_user}",
        "POSTGRES_PASSWORD=#{password}",
        "POSTGRES_DB=#{@postgres_db}"
      ],
      "Labels" => system_labels("database"),
      "HostConfig" => %{
        "NetworkMode" => @network,
        "Mounts" => [
          %{
            "Type" => "volume",
            "Source" => @postgres_volume,
            "Target" => "/var/lib/postgresql/data"
          }
        ],
        "RestartPolicy" => %{"Name" => "unless-stopped"}
      },
      "Healthcheck" => %{
        "Test" => ["CMD-SHELL", "pg_isready -U #{@postgres_user} -d #{@postgres_db}"],
        "Interval" => 2_000_000_000,
        "Timeout" => 5_000_000_000,
        "Retries" => 5
      }
    }

    with {:ok, %{"Id" => _id}} <-
           Client.post("/containers/create?name=#{@postgres_container}", body),
         {:ok, _} <- Client.post("/containers/#{@postgres_container}/start") do
      :ok
    else
      {:error, reason} -> {:error, {:postgres_create_failed, reason}}
    end
  end

  defp wait_for_postgres do
    Logger.info("Bootstrap: waiting for Postgres to accept connections...")
    do_wait_for_postgres(0)
  end

  defp do_wait_for_postgres(attempt) do
    if attempt >= wait_attempts() do
      {:error, :postgres_timeout}
    else
      case Client.get("/containers/#{@postgres_container}/json") do
        {:ok, %{"State" => %{"Health" => %{"Status" => "healthy"}}}} ->
          Logger.info("Bootstrap: Postgres is healthy")
          :ok

        _ ->
          Process.sleep(wait_interval_ms())
          do_wait_for_postgres(attempt + 1)
      end
    end
  end

  defp configure_repo(password) do
    container_host = @postgres_container

    repo_config = [
      username: @postgres_user,
      password: password,
      hostname: container_host,
      database: @postgres_db,
      port: 5432,
      pool_size: 10
    ]

    Application.put_env(:homelab, Homelab.Repo, repo_config)
    :ok
  end

  # --- Oban's dedicated Postgres instance (mirrors the app Postgres above) ----

  defp ensure_oban_postgres(password) do
    case Client.get("/containers/#{@oban_postgres_container}/json") do
      {:ok, %{"State" => %{"Running" => true}}} ->
        Logger.info("Bootstrap: Oban Postgres already running")
        :ok

      {:ok, %{"State" => %{"Running" => false}}} ->
        Logger.info("Bootstrap: starting existing Oban Postgres container")

        case Client.post("/containers/#{@oban_postgres_container}/start") do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:oban_postgres_start_failed, reason}}
        end

      {:error, {:not_found, _}} ->
        create_oban_postgres(password)

      {:error, reason} ->
        {:error, {:oban_postgres_check_failed, reason}}
    end
  end

  # Pull explicitly: the app DB runs a different image, so this one is not guaranteed to
  # be present from create_postgres/1.
  defp create_oban_postgres(password) do
    with :ok <- pull(@oban_postgres_image, @oban_postgres_image_repo, @oban_postgres_image_tag) do
      create_oban_postgres_container(password)
    end
  end

  defp create_oban_postgres_container(password) do
    Logger.info("Bootstrap: creating Oban Postgres container")

    body = %{
      "Image" => @oban_postgres_image,
      "Env" => [
        "POSTGRES_USER=#{@postgres_user}",
        "POSTGRES_PASSWORD=#{password}",
        "POSTGRES_DB=#{@oban_postgres_db}"
      ],
      "Labels" => system_labels("queue-database"),
      "HostConfig" => %{
        "NetworkMode" => @network,
        "Mounts" => [
          %{
            "Type" => "volume",
            "Source" => @oban_postgres_volume,
            "Target" => "/var/lib/postgresql/data"
          }
        ],
        "RestartPolicy" => %{"Name" => "unless-stopped"}
      },
      "Healthcheck" => %{
        "Test" => ["CMD-SHELL", "pg_isready -U #{@postgres_user} -d #{@oban_postgres_db}"],
        "Interval" => 2_000_000_000,
        "Timeout" => 5_000_000_000,
        "Retries" => 5
      }
    }

    with {:ok, %{"Id" => _id}} <-
           Client.post("/containers/create?name=#{@oban_postgres_container}", body),
         {:ok, _} <- Client.post("/containers/#{@oban_postgres_container}/start") do
      :ok
    else
      {:error, reason} -> {:error, {:oban_postgres_create_failed, reason}}
    end
  end

  defp wait_for_oban_postgres do
    Logger.info("Bootstrap: waiting for Oban Postgres to accept connections...")
    do_wait_for_oban_postgres(0)
  end

  defp do_wait_for_oban_postgres(attempt) do
    if attempt >= wait_attempts() do
      {:error, :oban_postgres_timeout}
    else
      case Client.get("/containers/#{@oban_postgres_container}/json") do
        {:ok, %{"State" => %{"Health" => %{"Status" => "healthy"}}}} ->
          Logger.info("Bootstrap: Oban Postgres is healthy")
          :ok

        _ ->
          Process.sleep(wait_interval_ms())
          do_wait_for_oban_postgres(attempt + 1)
      end
    end
  end

  defp configure_oban_repo(password) do
    oban_repo_config = [
      username: @postgres_user,
      password: password,
      hostname: @oban_postgres_container,
      database: @oban_postgres_db,
      port: 5432,
      pool_size: 6
    ]

    Application.put_env(:homelab, Homelab.ObanRepo, oban_repo_config)
    :ok
  end

  defp generate_password(length) do
    :crypto.strong_rand_bytes(length)
    |> Base.url_encode64(padding: false)
    |> binary_part(0, length)
  end
end
