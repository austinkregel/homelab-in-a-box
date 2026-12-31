defmodule Homelab.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    :ok = Homelab.CrashReports.install()
    :ok = Homelab.Observability.start(Homelab.Observability.config_from_env())

    case Homelab.Bootstrap.ensure_infrastructure() do
      :ok -> :ok
      {:error, reason} -> raise "Bootstrap failed: #{inspect(reason)}"
    end

    opts = [strategy: :one_for_one, name: Homelab.Supervisor]
    Supervisor.start_link(children(), opts)
  end

  @doc false
  # The supervision tree's children, in start order.
  def children do
    [
      HomelabWeb.Telemetry,
      Homelab.Repo,
      # Oban's repo points at a dedicated Postgres instance; start it before the
      # MigrationRunner so its job table can be migrated alongside the app DB.
      Homelab.ObanRepo,
      {DNSCluster, query: Application.get_env(:homelab, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Homelab.PubSub},
      {Task.Supervisor, name: Homelab.Workers.TaskSupervisor, max_children: 10},
      # Separate from the workers' pool: a TLS probe is per-open-page UI work, and
      # borrowing the bounded worker supervisor would let a handful of open deployment
      # pages starve real background jobs.
      {Task.Supervisor, name: Homelab.TlsProbeSupervisor},
      Homelab.Deployments.OperatorAction,
      Homelab.Services.ActivityLog,
      Homelab.MigrationRunner,
      # Needs the settings the runner just migrated and cached; stops the app before
      # anything below can route under a base domain that does not exist.
      Homelab.BaseDomainCheck,
      # The stack HIAB exports to is in the database; what records metrics for the export
      # can start only once it is known whether there is one.
      Homelab.Observability.StackExport,
      %{
        id: Homelab.Observability.MetricsBridge,
        start: {HomelabWeb.Telemetry, :start_otlp_bridge, []}
      },
      # Oban starts after migrations so its job table exists.
      {Oban, Application.fetch_env!(:homelab, Oban)},
      # For the backup services below, and for the pages that show backups.
      Homelab.Backups.Looks,
      %{
        id: Homelab.ServicesSupervisor,
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [services_children(), [strategy: :one_for_one, name: Homelab.ServicesSupervisor]]}
      },
      HomelabWeb.Endpoint
    ]
  end

  @impl true
  def config_change(changed, _new, removed) do
    HomelabWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp services_children do
    if Application.get_env(:homelab, :start_services, true) do
      [
        # Stands up Traefik on boot (before deploys need it), then keeps it up.
        Homelab.Services.GatewayProvisioner,
        Homelab.Services.Reconciler,
        Homelab.Services.DockerEventListener,
        Homelab.Services.BackupSupervisor,
        Homelab.Services.CertManager,
        Homelab.Services.MailCertificate,
        Homelab.Services.CatalogSyncer,
        Homelab.Services.MetricsCollector,
        Homelab.Services.RegistrarSyncer,
        Homelab.Services.WorkbenchJanitor,
        %{
          id: Homelab.Observability.StackConfig,
          start: {Task, :start_link, [Homelab.Observability.StackExport, :refresh_config, []]},
          restart: :temporary
        },
        # Last, so its first check finds the services above already started.
        Homelab.Services.SystemStatusMonitor
      ]
    else
      []
    end
  end
end
