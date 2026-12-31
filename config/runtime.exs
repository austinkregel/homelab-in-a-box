import Config

# Load .env file if it exists. Existing system env vars take precedence.
if File.exists?(".env") do
  Dotenvy.source!([".env", System.get_env()])
end

# Typed environment readers, used throughout this file. `env_bool` treats
# "true"/"1" as true and everything else (including unset) as false; `env_int`
# falls back to `default` when the variable is unset.
env_bool = fn name -> System.get_env(name) in ~w(true 1) end

env_int = fn name, default ->
  name |> System.get_env(to_string(default)) |> String.to_integer()
end

if System.get_env("PHX_SERVER") do
  config :homelab, HomelabWeb.Endpoint, server: true
end

config :homelab, HomelabWeb.Endpoint, http: [port: env_int.("PORT", 4000)]

# Storage roots for the adoption/migration flow. `adoption_root` delimits which
# of your existing bind mounts are in-scope for discovery; `managed_root` is the
# local disk where plane-managed volumes physically live. Both default to sane
# values in their modules and can also be overridden at runtime from
# Settings -> Infrastructure (which wins over these). Set them to match your host.
if adoption_root = System.get_env("HOMELAB_ADOPTION_ROOT") do
  config :homelab, :adoption_root, adoption_root
end

if managed_root = System.get_env("HOMELAB_MANAGED_ROOT") do
  config :homelab, :managed_root, managed_root
end

# Where the adoption backup gate writes its verified copies. It defaulted to the
# system temp dir — INSIDE this container — so the one restorable copy standing
# between an adoption and the operator's data disappeared with the container. Point
# it at a mounted path that outlives us.
if backup_root = System.get_env("HOMELAB_BACKUP_ROOT") do
  config :homelab, :backup_root, backup_root
end

# The public base domain (e.g. homelab.example.com). Config.base_domain/0 uses it only
# while no `base_domain` is saved in Settings; the saved one wins. Kept under its own
# key: `:base_domain` is the test-only override that outranks the saved setting.
#
# Checked with the same `Hostname` rules a domain saved in Settings is: every route, the
# registry and the wildcard certificate are built from it, so a value that is not a
# hostname stops the boot instead of producing routes Traefik cannot parse.
if base_domain = System.get_env("HOMELAB_BASE_DOMAIN") do
  unless Homelab.Networking.Hostname.valid?(base_domain) do
    raise """
    environment variable HOMELAB_BASE_DOMAIN is not a hostname: #{inspect(base_domain)}.
    Set it to the public base domain, a hostname with at least two labels such as
    homelab.example.com, or unset it.
    """
  end

  config :homelab, :env_base_domain, Homelab.Networking.Hostname.normalize(base_domain)
end

# Emergency, non-OIDC admin login (see Homelab.Auth.BreakGlass). The token is NOT
# an env var: it lives in a file, and a successful login CONSUMES (deletes) it so
# it can't be reused. The route 404s until the file holds a >= 24-char token.
# Arm it by writing that file (defaults into the homelab-iab-secrets volume), e.g.
#   docker exec homelab bin/homelab rpc 'IO.puts(Homelab.Auth.BreakGlass.arm!())'
config :homelab, :breakglass,
  token_file:
    System.get_env(
      "HOMELAB_BREAKGLASS_TOKEN_FILE",
      Path.join(System.get_env("HOMELAB_SECRETS_DIR", "/run/secrets"), "breakglass_token")
    ),
  user: System.get_env("HOMELAB_BREAKGLASS_USER", "breakglass")

# The Docker daemon's socket, whether or not the app provisions its own database: every
# Docker call the app makes (`Homelab.Docker.ReqClient`) goes through it, not only
# self-provisioning. Unset, config/config.exs's /var/run/docker.sock stands. Never in
# test, where config/test.exs leaves the socket unset so no `mix test` run can reach the
# host's daemon.
if config_env() != :test do
  if docker_socket = System.get_env("DOCKER_SOCKET") do
    if String.trim(docker_socket) == "" do
      raise """
      environment variable DOCKER_SOCKET is set but blank.
      Set it to the path of the Docker daemon's Unix socket, such as
      /var/run/docker.sock, or unset it to use /var/run/docker.sock.
      """
    end

    config :homelab, :docker_socket, docker_socket
  end
end

# dev.exs binds loopback, which a published container port cannot reach. The compose
# `app` service sets this to listen on every IPv4 interface; it changes nothing else.
if config_env() == :dev and env_bool.("HOMELAB_DEV_LISTEN_ALL") do
  config :homelab, HomelabWeb.Endpoint, http: [ip: {0, 0, 0, 0}]
end

if config_env() == :prod do
  if System.get_env("BOOTSTRAP") do
    raise """
    environment variable BOOTSTRAP is set, and it no longer does anything: remove it.

    Which database the app uses is now decided by DATABASE_URL alone. Set DATABASE_URL
    (and OBAN_DATABASE_URL) to use databases you manage, or leave both unset and the app
    runs its own Postgres through the Docker socket. Migrations run on every boot.
    """
  end

  # A variable set to nothing is a mistake to name, not an unset variable.
  fetch_url = fn name ->
    case System.get_env(name) do
      nil ->
        nil

      value ->
        if String.trim(value) == "" do
          raise "environment variable #{name} is set but blank. " <>
                  "Set it to a database URL, e.g. ecto://USER:PASS@HOST/DATABASE, or unset it."
        end

        value
    end
  end

  database_url = fetch_url.("DATABASE_URL")
  oban_database_url = fetch_url.("OBAN_DATABASE_URL")

  cond do
    database_url ->
      maybe_ipv6 = if env_bool.("ECTO_IPV6"), do: [:inet6], else: []

      config :homelab, Homelab.Repo,
        url: database_url,
        pool_size: env_int.("POOL_SIZE", 10),
        socket_options: maybe_ipv6

      # Oban uses its OWN database (separate instance recommended) to keep its job
      # churn off the main app DB.
      oban_database_url ||
        raise """
        environment variable OBAN_DATABASE_URL is missing.
        DATABASE_URL is set, so the app uses the databases you manage, and Oban runs on a
        dedicated database to isolate its load from the app DB.
        For example: ecto://USER:PASS@HOST/homelab_oban
        """

      config :homelab, Homelab.ObanRepo,
        url: oban_database_url,
        pool_size: env_int.("OBAN_POOL_SIZE", 6),
        socket_options: maybe_ipv6

    oban_database_url ->
      raise """
      environment variable OBAN_DATABASE_URL is set but DATABASE_URL is not.
      With DATABASE_URL unset the app runs its own Postgres for both databases and would
      ignore OBAN_DATABASE_URL. Set DATABASE_URL too, or unset OBAN_DATABASE_URL.
      """

    true ->
      config :homelab, provision_database: true
  end

  # Secrets are persisted to a durable directory (mount the `homelab-iab-secrets`
  # volume at HOMELAB_SECRETS_DIR) so they survive container restarts. An
  # explicit env var always wins — that is how you supply a Docker/Swarm secret.
  #
  # secret_key_base is also the key that encrypts every credential stored in the
  # database (see Homelab.Crypto), so one is only made when there never was one. A file
  # that is there and gives no key means the key was lost, and a new one would leave
  # everything encrypted with it unreadable.
  secrets_dir = System.get_env("HOMELAB_SECRETS_DIR", "/run/secrets")

  fetch_or_create_secret = fn name, generate ->
    path = Path.join(secrets_dir, name)

    case File.read(path) do
      {:ok, contents} ->
        value = String.trim(contents)

        if value == "" do
          raise """
          The secret file #{path} is empty.

          It holds the key that encrypts every password and token in the database.
          Restore it from your backup of the homelab-iab-secrets volume. On a new
          install with nothing in its database, delete the file and one is made.
          """
        end

        value

      {:error, reason} when reason != :enoent ->
        raise """
        Could not read #{path} (#{:file.format_error(reason)}).

        It holds the key that encrypts every password and token in the database, so the
        app does not start without it. Make the file readable, then start the app again.
        """

      {:error, :enoent} ->
        value = generate.()
        _ = File.mkdir_p(secrets_dir)

        case File.write(path, value) do
          :ok ->
            value

          {:error, reason} ->
            raise """
            Could not persist #{name} to #{path} (#{:file.format_error(reason)}).

            An ephemeral #{name} is regenerated on every boot, and since it is also the
            key encrypting every credential in the database, each boot would leave the
            previous boot's settings and deployment secrets undecryptable. Mount the
            homelab-iab-secrets volume at #{secrets_dir}, set HOMELAB_SECRETS_DIR to a
            durable directory, or supply #{String.upcase(name)} as an environment
            variable.
            """
        end
    end
  end

  secret_key_base =
    case System.get_env("SECRET_KEY_BASE") do
      nil ->
        fetch_or_create_secret.("secret_key_base", fn ->
          Base.encode64(:crypto.strong_rand_bytes(48))
        end)

      value ->
        if String.trim(value) == "" do
          raise """
          environment variable SECRET_KEY_BASE is set but blank.
          Set it to the key this install was started with, or unset it to use the one in
          #{Path.join(secrets_dir, "secret_key_base")}.
          """
        end

        value
    end

  host =
    System.get_env("PHX_HOST") ||
      raise """
      environment variable PHX_HOST is missing.
      Set it to the public hostname users reach this app at, e.g. homelab.example.com
      """

  scheme = System.get_env("PHX_SCHEME", "https")
  url_port = env_int.("PHX_PORT", 443)

  config :homelab, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :homelab, HomelabWeb.Endpoint,
    url: [host: host, port: url_port, scheme: scheme],
    # The origins the LiveView socket accepts. Loopback is the published 127.0.0.1:4000,
    # usually reached through an SSH tunnel, and it is the only way in while there is no
    # Traefik. No port is named: a tunnel's local end can be any port.
    check_origin: ["//#{host}", "//localhost", "//127.0.0.1"],
    http: [
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # Structured JSON logs in production for easier aggregation/searching.
  config :logger, :default_handler,
    formatter: LoggerJSON.Formatters.Basic.new(metadata: [:request_id])
end
