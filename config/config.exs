# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :homelab,
  ecto_repos: [Homelab.Repo, Homelab.ObanRepo],
  generators: [timestamp_type: :utc_datetime],
  # NOTE: :base_domain is not set here for the same reason as :orchestrator below:
  # `Config.base_domain/0` reads it before the `base_domain` Setting, so a value here
  # would hide the domain saved in Settings. It is a test-only override; the
  # HOMELAB_BASE_DOMAIN fallback lives under :env_base_domain (config/runtime.exs).
  # NOTE: :orchestrator is deliberately NOT set here. `Config.active_driver/2` reads
  # the application env BEFORE Settings, so pinning it would override the operator's
  # choice in Settings → Orchestrator and make that control a no-op — leaving no way
  # off Swarm. The selection lives in Settings; `Bootstrap.backfill_orchestrator/0`
  # records one on first boot. Tests still pin it (config/test.exs) to inject a mock.
  docker_client: Homelab.Docker.ReqClient,
  # The daemon ReqClient talks to. config/runtime.exs replaces it with DOCKER_SOCKET when
  # that is set; config/test.exs clears it.
  docker_socket: "/var/run/docker.sock",
  gateway: Homelab.Gateways.Traefik

# Configure the endpoint
config :homelab, HomelabWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: HomelabWeb.ErrorHTML, json: HomelabWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Homelab.PubSub,
  live_view: [signing_salt: "fyhX1vsF"]

# Configure Oban (durable, ordered deployment releases).
# Runs against its OWN repo/Postgres instance (Homelab.ObanRepo) to keep job
# churn off the main DB. Kept deliberately light: one queue, the process-group
# notifier (no LISTEN/NOTIFY chatter), prune old jobs, and Lifeline to rescue
# jobs that were executing when a node crashed (crash-resume).
config :homelab, Oban,
  repo: Homelab.ObanRepo,
  notifier: Oban.Notifiers.PG,
  queues: [releases: 4],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(30)}
  ]

# Maps release-step types to their handler module for the ReleaseRunner saga.
# Unlisted types fall back to the Noop handler (the saga engine still runs).
config :homelab, :release_step_handlers, %{
  # Greenfield deploy steps.
  provision_credentials: Homelab.Deployments.ReleaseSteps.ProvisionCredentials,
  # The shared ingress proxy, ensured before any container of a routed release exists.
  ensure_ingress_proxy: Homelab.Deployments.ReleaseSteps.EnsureIngressProxy,
  # A netns stack's images, pulled before the donor or any child is replaced.
  pull_image: Homelab.Deployments.ReleaseSteps.PullImage,
  # The network a routed container shares with Traefik, made before anything is replaced.
  ensure_route_network: Homelab.Deployments.ReleaseSteps.EnsureRouteNetwork,
  # A Reclaim's Swarm service, removed once its image is pulled.
  remove_swarm_service: Homelab.Deployments.ReleaseSteps.RemoveSwarmService,
  # ...and its task containers, awaited gone before the container step deploys.
  await_swarm_tasks: Homelab.Deployments.ReleaseSteps.AwaitSwarmTasks,
  # What works before an app is moved onto its route network, asked right before that.
  record_routes: Homelab.Deployments.ReleaseSteps.RecordRoutes,
  # The previous containers of a netns stack, or of an app moved onto its route network,
  # set aside before any member is replaced and removed once every new member is proven.
  set_aside_stack: Homelab.Deployments.ReleaseSteps.SetAsideStack,
  remove_previous_stack: Homelab.Deployments.ReleaseSteps.RemovePreviousStack,
  dependency_container: Homelab.Deployments.ReleaseSteps.DeployContainer,
  # Applies the credentials ProvisionCredentials only *declared*: a datastore whose
  # volume already has data ignores MARIADB_USER/PASSWORD entirely (init runs once,
  # on an empty data dir), so the app would be handed a password the DB never took.
  ensure_datastore_grants: Homelab.Deployments.ReleaseSteps.EnsureDatastoreGrants,
  # Creates the databases HOMELAB_DATABASES declares. Runs every release because the
  # engines only honour their own database env on first init, on an empty data dir.
  ensure_databases: Homelab.Deployments.ReleaseSteps.EnsureDatabases,
  app_container: Homelab.Deployments.ReleaseSteps.DeployContainer,
  # Same handler as the containers above — a netns child is deployed exactly like any
  # other, it just has to happen after the donor whose namespace it names.
  netns_child_container: Homelab.Deployments.ReleaseSteps.DeployContainer,
  await_health: Homelab.Deployments.ReleaseSteps.AwaitHealth,
  # The name-publishing half of a routed release: the local Domain row, then the
  # external A records, then reachability. All three only after the app is healthy.
  sync_domain: Homelab.Deployments.ReleaseSteps.SyncDomain,
  publish_dns: Homelab.Deployments.ReleaseSteps.PublishDns,
  publish_ingress: Homelab.Deployments.ReleaseSteps.PublishIngress,
  # A mail server's first release.
  set_up_mail_server: Homelab.Deployments.ReleaseSteps.SetUpMailServer,
  copy_mail_certificate: Homelab.Deployments.ReleaseSteps.CopyMailCertificate,
  publish_mail_records: Homelab.Deployments.ReleaseSteps.PublishMailRecords,
  # The Authentik HIAB installs, set up once it answers at its address.
  set_up_authentik: Homelab.Authentik.SetUp,
  # An app the release deployed another in place of, deleted with its volumes.
  remove_replaced_app: Homelab.Deployments.ReleaseSteps.RemoveReplacedApp,
  # Reachability as a browser sees it, after everything that grants it has run.
  verify_public_url: Homelab.Deployments.ReleaseSteps.VerifyPublicUrl,
  # Whether Traefik gets an answer from an app moved onto its route network.
  verify_route: Homelab.Deployments.ReleaseSteps.VerifyRoute,
  # Adoption steps.
  backup_verify: Homelab.Deployments.ReleaseSteps.BackupVerify,
  quiesce_old: Homelab.Deployments.ReleaseSteps.QuiesceOld,
  migrate_volume: Homelab.Deployments.ReleaseSteps.MigrateCopy,
  resume_old: Homelab.Deployments.ReleaseSteps.ResumeOld,
  adopt_credentials: Homelab.Deployments.ReleaseSteps.AdoptCredentials,
  adopt_volume: Homelab.Deployments.ReleaseSteps.AdoptVolume,
  adopt_container: Homelab.Deployments.ReleaseSteps.AdoptContainer,
  verify_integrity: Homelab.Deployments.ReleaseSteps.VerifyIntegrity
}

# Real migrations copy through a throwaway helper container so uid:gid is
# preserved and the containerized plane can reach both paths. Tests override
# this with the in-process LocalCopyEngine (see config/test.exs).
config :homelab, :migrate_copy_engine, Homelab.Deployments.Migrate.ContainerCopyEngine

# Workbench scratch workspace (disk-backed, no DB). `root` holds per-user
# upload dirs joined into build contexts; `quota_bytes` caps each; the janitor
# purges dirs untouched for `ttl_hours`.
config :homelab, :workbench,
  root: Path.join(System.tmp_dir!(), "homelab-workbench"),
  quota_bytes: 1_073_741_824,
  ttl_hours: 24

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :homelab, Homelab.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  homelab: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.1.12",
  homelab: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# What a page or an API client sends is logged at debug level. A parameter whose name
# contains one of these is logged without its value: the environment of a deployment, the
# compose file it is imported from, and the credentials of Settings.
config :phoenix, :filter_parameters, ~w(
  env value compose_yaml password secret token api_key access_key
)

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
