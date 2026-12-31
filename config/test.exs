import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :homelab, Homelab.Repo,
  username: "homelab",
  password: "homelab",
  hostname: System.get_env("DB_HOST", "localhost"),
  port: String.to_integer(System.get_env("DB_PORT", "5433")),
  database: "homelab_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  # DBConnection opens the whole pool at Repo start, so this is a per-`mix test`
  # -process cost, not a per-test one. `POOL_SIZE` exists so several concurrent
  # test runs (agents working disjoint file sets, each with its own
  # MIX_TEST_PARTITION) can fit under the server's max_connections without
  # editing this file — see the note in docker-compose.yml.
  pool_size:
    String.to_integer(System.get_env("POOL_SIZE") || to_string(System.schedulers_online() * 2)),
  # Wait out a busy moment instead of dropping the request (default 50ms/1000ms).
  # Load-bearing whenever POOL_SIZE is lowered: without it, an under-provisioned
  # pool surfaces as `DBConnection` queue timeouts that read like test failures.
  queue_target: 5_000,
  queue_interval: 10_000

# In test, the Oban repo uses the SQL sandbox. Oban itself runs in manual testing
# mode (no queues, plugins, or notifier) so jobs only run when a test drains them.
#
# The Oban repo points at its own Postgres server (docker-compose: oban-postgres,
# port 5434), mirroring dev/prod topology. Keep it off the app DB's server when
# that server runs TimescaleDB: `shared_preload_libraries=timescaledb` installs
# planner hooks for *every* database on the server, and the added overhead makes
# this deliberately tiny pool time out under the parallel suite.
#
# A single-Postgres setup (CI) shares one server by pointing DB_OBAN_PORT at it.
config :homelab, Homelab.ObanRepo,
  username: "homelab",
  password: "homelab",
  hostname: System.get_env("DB_OBAN_HOST", System.get_env("DB_HOST", "localhost")),
  port: String.to_integer(System.get_env("DB_OBAN_PORT", "5434")),
  database: "homelab_oban_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  # Oban runs in manual testing mode and barely touches its repo, so this pool
  # stays small — when both test repos share one Postgres server (CI), a large
  # pool here would exhaust max_connections. It is not 2, though: every ConnCase
  # test checks out a sandbox owner here, so a 2-connection pool queue-times-out
  # under the parallel suite whenever the machine is loaded.
  pool_size: 6,
  # Wait out a busy moment instead of dropping the request (default 50ms/1000ms).
  queue_target: 500,
  queue_interval: 5_000

config :homelab, Oban, testing: :manual

# `Oban.Repo.transaction/3` treats `Postgrex.Error` as retryable: 5 attempts with a
# 500ms-scaling backoff, ~5s of sleeping, before it reraises. A test that breaks the
# Oban backend on purpose is asserting the raise, not the backoff.
config :oban, Oban.Repo, retry_opts: [retry: 1]

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :homelab, HomelabWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "au2uxB3bjAlvrzebp8Zth7T3k6UoMyViTcIl9vvnmsP4EIyfXsqJm9cK7Dz4oMOM",
  server: false

# In test we don't send emails
config :homelab, Homelab.Mailer, adapter: Swoosh.Adapters.Test

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Use mock implementations for all behaviours in tests
config :homelab,
  orchestrator: Homelab.Mocks.Orchestrator,
  identity_broker: Homelab.Mocks.IdentityBroker,
  gateway: Homelab.Mocks.Gateway,
  public_dns_provider: Homelab.Mocks.DnsProvider,
  internal_dns_provider: Homelab.Mocks.DnsProvider,
  registrar: Homelab.Mocks.RegistrarProvider,
  # Default to a daemon that is not part of a Swarm and answers nothing else, so
  # incidental Docker callers behave as they did with no daemon while a release planned
  # for a deployment with a workload learns that it is not stranded on Swarm (see
  # `Homelab.Docker.PlainEngineClient`). Docker-focused tests opt in per process with
  # `Process.put(:docker_client, Homelab.Mocks.DockerClient)`.
  docker_client: Homelab.Docker.PlainEngineClient,
  # No Docker socket: the host's /var/run/docker.sock is a real daemon running real
  # workloads. A test that uses `Homelab.Docker.ReqClient` sets the base URL of the daemon
  # it means (a Bypass server, or the throwaway Swarm manager of `Homelab.SwarmTestDaemon`),
  # and a request made without one raises instead of reaching the host's.
  docker_socket: nil,
  # As if the container were started with HOMELAB_BASE_DOMAIN=homelab.local (what
  # config/runtime.exs stores it as): the app refuses to start with no base domain, and
  # a saved `base_domain` Setting still wins over this. Tests of the unconfigured case
  # delete it.
  env_base_domain: "homelab.local",
  # Never open a real TLS connection from a test that merely mounts a page.
  tls_probe: Homelab.Networking.TlsProbeStub,
  # Nor a real DNS query: the ACME gate asks whether the base domain resolves on every
  # `ensure_traefik/0`, and the factory's domains are made-up names on a host whose
  # resolver may not answer at all. `true` is the state nearly every test wants — ACME
  # enabled — so the gate itself is exercised by setting this per test.
  dns_readiness_check: true,
  # Nor a real HTTPS request: `verify_public_url` is planned on every routed release, and
  # the factory's domains are made-up names.
  url_probe: Homelab.Networking.UrlProbeStub,
  # Nor a request to a Traefik, which is asked whether a moved app's route answers.
  traefik_access: Homelab.Infrastructure.TraefikAccessStub,
  # Nor a helper container on the network of a host, for its routes.
  host_routes: Homelab.Docker.HostRoutesStub,
  # Nothing is kept of them from one test to the next, and they are read by the one who asks.
  host_routes_ms: 0,
  host_routes_again_ms: 0,
  host_routes_in: :caller,
  route_move_timeout_ms: 50,
  route_record_within_ms: 20,
  verify_route_interval_ms: 5,
  # Nor a real registry or GitHub request: catalog metadata enrichment fans out to
  # registry-1.docker.io, ghcr.io and raw.githubusercontent.com from a Task started on
  # mount, for whatever image the entry names. The seam is at the caller
  # (`MetadataEnricher`), so each enricher is still tested directly against Bypass.
  image_inspector: Homelab.Catalog.Enrichers.ImageInspectorStub,
  repo_scanner: Homelab.Catalog.Enrichers.RepoScannerStub,
  # Nor a real registry for the version picker: a deployment's Settings tab lists the
  # image's tags on open. Tests that exercise listing point the real client at
  # `Homelab.FakeRegistry`.
  registry_client: Homelab.Registries.OfflineRegistryClient,
  # The URL check polls. Tests that stage an unreachable URL are asserting the timeout
  # path, and must not spend the production 90s doing it.
  verify_url_timeout_ms: 50,
  verify_url_interval_ms: 10,
  # The same for the mail server's certificate, which never comes in some tests.
  mail_certificate_timeout_ms: 50,
  mail_certificate_poll_ms: 10,
  # How long a container without a healthcheck must run before it counts as up
  # (`AwaitHealth.stable_ms/0`). At 0 one running counts at once, as most tests'
  # daemons report no start time; tests of the window set it.
  await_health_stable_ms: 0,
  start_services: false,
  # No registry driver by default, for the same reason: catalog search calls out to
  # hub.docker.com the moment a driver is configured. Tests that exercise a driver
  # install their own — either a stub module, or the real
  # `Homelab.Registries.DockerHub` pointed at Bypass.
  registries: [],
  # In-process copy (no helper container) so migration steps run against temp dirs.
  migrate_copy_engine: Homelab.Deployments.Migrate.LocalCopyEngine

# Point the Workbench workspace at an isolated tmp dir per test partition so
# tests never touch a real user's scratch space.
config :homelab, :workbench,
  root:
    Path.join(
      System.tmp_dir!(),
      "homelab-workbench-test#{System.get_env("MIX_TEST_PARTITION")}"
    ),
  quota_bytes: 1_073_741_824,
  ttl_hours: 24

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true
