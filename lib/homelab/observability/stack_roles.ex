defmodule Homelab.Observability.StackRoles do
  @moduledoc """
  The ten apps of the observability stack: what each one runs, and the configuration
  files HIAB writes for it.

  Nothing here touches Docker or the database. `template/1` is what every install of a
  role shares, `deployment/2` depends on the install, described by a `t:context/0`, and
  `files/2` on the names the members answer to.

  The members reach each other by their container names on the space's network. Their
  configuration is mounted read-only from a volume of its own, which
  `Homelab.Observability.Stacks` writes.
  """

  alias Homelab.Catalog.Enrichers.DatabaseDetector

  @roles [
    :metrics,
    :logs,
    :traces,
    :query_router,
    :alerts,
    :rules,
    :scraper,
    :containers,
    :log_collector,
    :dashboards
  ]

  @config_dir "/etc/hiab"
  @grafana_provisioning "/etc/grafana/provisioning"

  # How often a member looks for a changed configuration file.
  @reload "30s"

  @log_labels ~w(homelab.tenant homelab.app homelab.deployment_id)

  @rules_dir "priv/vmalert"

  # The signal each file of rules is evaluated on.
  @rule_files [metrics: "hiab.rules.yml", logs: "hiab-logs.rules.yml"]

  for {_signal, file} <- @rule_files, do: @external_resource(Path.join(@rules_dir, file))

  @rules for {signal, file} <- @rule_files,
             do: {signal, file, File.read!(Path.join(@rules_dir, file))}

  @typedoc """
  What an install needs to know:

    * `hosts` - the name each role answers to on the space's network
    * `retention_days` - how long metrics, logs and traces are kept
    * `docker_root` - where the daemon keeps its data on the host
    * `grafana_domain` - the address Grafana is opened at, or nil
  """
  @type context :: %{
          hosts: %{atom() => String.t()},
          retention_days: pos_integer(),
          docker_root: String.t(),
          grafana_domain: String.t() | nil
        }

  @doc "Every role, in the order they are deployed. Grafana is last: it reads from the rest."
  def all, do: @roles

  @doc "The container labels that say which app a metric or a log line belongs to."
  def log_labels, do: @log_labels

  @doc "The port a role listens on."
  def port(:metrics), do: 8428
  def port(:logs), do: 9428
  def port(:traces), do: 10_428
  def port(:query_router), do: 8427
  def port(:alerts), do: 9093
  def port(:rules), do: 8880
  def port(:scraper), do: 8429
  def port(:containers), do: 8080
  def port(:log_collector), do: 9429
  def port(:dashboards), do: 3000

  @doc """
  Where HIAB sends `signal`: the role that stores it and the path it takes OTLP at.
  """
  def ingest(:traces), do: {:traces, "/insert/opentelemetry/v1/traces"}
  def ingest(:metrics), do: {:metrics, "/opentelemetry/v1/metrics"}
  def ingest(:logs), do: {:logs, "/insert/opentelemetry/v1/logs"}

  @doc "The `source` of the stack's app templates."
  def source, do: "observability"

  @doc "The attributes of the role's app template."
  def template(role) do
    {slug, name, image, version, description} = app(role)

    %{
      slug: slug,
      name: name,
      image: "#{image}:#{version}",
      version: version,
      description: description,
      category: "monitoring",
      source: source(),
      source_id: to_string(role),
      exposure_mode: if(role == :dashboards, do: :private, else: :service),
      auth_integration: false,
      auth_mode: :none,
      image_origin: :registry,
      ports: [%{"internal" => port(role), "role" => "web", "published" => false}],
      volumes: [],
      resource_limits: limits(role),
      health_check: health_check(role)
    }
  end

  defp app(:metrics),
    do:
      {"victoria-metrics", "VictoriaMetrics", "victoriametrics/victoria-metrics", "v1.158.0",
       "Stores metrics"}

  defp app(:logs),
    do:
      {"victoria-logs", "VictoriaLogs", "victoriametrics/victoria-logs", "v1.56.0", "Stores logs"}

  defp app(:traces),
    do:
      {"victoria-traces", "VictoriaTraces", "victoriametrics/victoria-traces", "v0.13.0",
       "Stores traces"}

  defp app(:query_router),
    do: {"vmauth", "vmauth", "victoriametrics/vmauth", "v1.158.0", "Routes vmalert's queries"}

  defp app(:alerts),
    do:
      {"alertmanager", "Alertmanager", "prom/alertmanager", "v0.35.1", "Groups and routes alerts"}

  defp app(:rules),
    do: {"vmalert", "vmalert", "victoriametrics/vmalert", "v1.158.0", "Evaluates alert rules"}

  defp app(:scraper),
    do:
      {"vmagent", "vmagent", "victoriametrics/vmagent", "v1.158.0",
       "Scrapes Traefik and cAdvisor"}

  defp app(:containers),
    do: {"cadvisor", "cAdvisor", "ghcr.io/google/cadvisor", "v0.61.1", "Measures each container"}

  defp app(:log_collector),
    do: {"vlagent", "vlagent", "victoriametrics/vlagent", "v1.56.0", "Reads every app's logs"}

  defp app(:dashboards),
    do: {"grafana", "Grafana", "grafana/grafana-oss", "13.0.2", "Dashboards"}

  # `cpu_shares` of 1000 is one CPU. None asks for more, so the stack starts on a host
  # that has only one.
  defp limits(role) when role in [:metrics, :logs], do: limits(1024, 1000)
  defp limits(role) when role in [:traces, :containers, :dashboards], do: limits(512, 1000)
  defp limits(_role), do: limits(256, 500)

  defp limits(memory_mb, cpu_shares),
    do: %{"memory_mb" => memory_mb, "cpu_shares" => cpu_shares}

  # VictoriaLogs, VictoriaTraces and vlagent have no shell or wget to run a check with,
  # and cAdvisor's image brings its own.
  defp health_check(role) when role in [:logs, :traces, :log_collector, :containers], do: %{}
  defp health_check(:alerts), do: wget(:alerts, "/-/healthy")
  defp health_check(:dashboards), do: wget(:dashboards, "/api/health")
  defp health_check(role), do: wget(role, "/health")

  defp wget(role, path),
    do: %{"command" => "wget -qO- http://127.0.0.1:#{port(role)}#{path} > /dev/null"}

  @doc """
  The attributes of the role's deployment, besides its space and template.

  The addresses and the retention belong to this install, so they are on the deployment
  rather than on the template.
  """
  def deployment(role, context) do
    role
    |> settings(context)
    |> Map.put(:command_override, command(role, context))
    |> Map.put(:volumes_override, volumes(role, context))
  end

  defp settings(:dashboards, %{grafana_domain: domain}) do
    url = if domain, do: %{"GF_SERVER_ROOT_URL" => "https://#{domain}"}, else: %{}

    env =
      Map.merge(url, %{
        "GF_PLUGINS_PREINSTALL" =>
          "victoriametrics-metrics-datasource@1.0.3,victoriametrics-logs-datasource@0.36.1",
        "GF_SECURITY_ADMIN_PASSWORD" => DatabaseDetector.generate_secret()
      })

    %{domain: domain, env_overrides: env}
  end

  defp settings(_role, _context), do: %{}

  @doc "The role's command line, or nil for the image's own."
  def command(role, %{retention_days: days})
      when role in [:metrics, :logs, :traces] do
    [
      "-storageDataPath=/storage",
      "-retentionPeriod=#{days}d",
      "-httpListenAddr=:#{port(role)}"
    ]
  end

  def command(:query_router, _context),
    do: ["-auth.config=#{@config_dir}/auth.yml", "-configCheckInterval=#{@reload}"]

  def command(:alerts, _context),
    do: ["--config.file=#{@config_dir}/alertmanager.yml", "--storage.path=/alertmanager"]

  def command(:rules, %{hosts: hosts}) do
    [
      "-datasource.url=#{url(:query_router, hosts)}",
      "-rule=#{@config_dir}/*.rules.yml",
      "-notifier.url=#{url(:alerts, hosts)}",
      "-remoteWrite.url=#{url(:metrics, hosts)}",
      "-remoteRead.url=#{url(:metrics, hosts)}",
      "-configCheckInterval=#{@reload}"
    ]
  end

  def command(:scraper, %{hosts: hosts}) do
    [
      "-promscrape.config=#{@config_dir}/scrape.yml",
      "-promscrape.configCheckInterval=#{@reload}",
      "-remoteWrite.url=#{url(:metrics, hosts)}/api/v1/write",
      "-remoteWrite.tmpDataPath=/queue"
    ]
  end

  def command(:containers, _context) do
    [
      "-docker_only=true",
      "-housekeeping_interval=15s",
      "-store_container_labels=false",
      "-whitelisted_container_labels=#{Enum.join(@log_labels, ",")}"
    ]
  end

  def command(:log_collector, %{hosts: hosts}) do
    [
      "-fileCollector.glob=/var/lib/docker/containers/*/*-json.log",
      "-fileCollector.msgField=log",
      "-fileCollector.timeField=time",
      "-fileCollector.streamFields=attrs.homelab.tenant,attrs.homelab.app",
      "-fileCollector.checkpointsPath=/queue/checkpoints.json",
      "-remoteWrite.url=#{url(:logs, hosts)}/insert/native",
      "-remoteWrite.tmpDataPath=/queue"
    ]
  end

  def command(:dashboards, _context), do: nil

  defp url(role, hosts), do: "http://#{Map.fetch!(hosts, role)}:#{port(role)}"

  defp volumes(role, context) do
    data = for path <- data_paths(role), do: %{"container_path" => path, "type" => "volume"}

    config =
      case config_path(role) do
        nil -> []
        path -> [%{"container_path" => path, "type" => "volume", "read_only" => true}]
      end

    data ++ config ++ host_mounts(role, context)
  end

  defp data_paths(role) when role in [:metrics, :logs, :traces], do: ["/storage"]
  defp data_paths(role) when role in [:scraper, :log_collector], do: ["/queue"]
  defp data_paths(:alerts), do: ["/alertmanager"]
  defp data_paths(:dashboards), do: ["/var/lib/grafana"]
  defp data_paths(_role), do: []

  # cAdvisor asks the daemon where its data is and looks there, so the folder is mounted
  # at its own path. Mounted anywhere else, cAdvisor reports no containers.
  defp host_mounts(:containers, %{docker_root: root}) do
    [
      host("/var/run/docker.sock"),
      host("/sys"),
      host("/proc", "/rootfs/proc"),
      host(root),
      host(root, "/rootfs" <> root)
    ]
  end

  defp host_mounts(:log_collector, %{docker_root: root}),
    do: [host(Path.join(root, "containers"), "/var/lib/docker/containers")]

  defp host_mounts(_role, _context), do: []

  defp host(source, target \\ nil) do
    %{
      "container_path" => target || source,
      "source" => source,
      "type" => "bind",
      "read_only" => true
    }
  end

  @doc "Where the role's configuration is mounted, or nil when HIAB writes none for it."
  def config_path(:dashboards), do: @grafana_provisioning

  def config_path(role) when role in [:query_router, :alerts, :rules, :scraper],
    do: @config_dir

  def config_path(_role), do: nil

  @doc """
  Whether the role has to be restarted to take up a changed configuration file. The
  others look for changes themselves.
  """
  def restart_on_change?(role), do: role in [:alerts, :dashboards]

  @doc "The roles named in this role's configuration files."
  def reads_from(:query_router), do: [:metrics, :logs]
  def reads_from(:scraper), do: [:containers]
  def reads_from(:dashboards), do: [:metrics, :logs, :traces]
  def reads_from(_role), do: []

  @doc """
  The role's configuration files, as `{path under config_path/1, contents}`, given the
  name each role answers to and which of HIAB's own signals the stack receives.

  The alert rules on a signal HIAB does not send are left out: the one for HIAB being down
  would fire for as long as it does not.
  """
  def files(role, hosts, received)

  def files(:rules, _hosts, received) do
    for {signal, file, rules} <- @rules,
        do: {file, if(signal in received, do: rules, else: "groups: []\n")}
  end

  def files(role, hosts, _received), do: files(role, hosts)

  defp files(:query_router, hosts) do
    [
      {"auth.yml",
       """
       unauthorized_user:
         url_map:
           - src_paths: ["/select/logsql/.*"]
             url_prefix: "#{url(:logs, hosts)}"
           - src_paths: ["/.*"]
             url_prefix: "#{url(:metrics, hosts)}"
       """}
    ]
  end

  # A receiver with no integration: alerts are grouped and shown by Alertmanager, and sent
  # nowhere. Its built-in configuration posts them to 127.0.0.1.
  defp files(:alerts, _hosts) do
    [
      {"alertmanager.yml",
       """
       route:
         receiver: hiab
         group_by: [alertname]
       receivers:
         - name: hiab
       """}
    ]
  end

  defp files(:scraper, hosts) do
    [
      {"scrape.yml",
       """
       global:
         scrape_interval: 15s
       scrape_configs:
         - job_name: cadvisor
           static_configs:
             - targets: ["#{Map.fetch!(hosts, :containers)}:#{port(:containers)}"]
         - job_name: traefik
           static_configs:
             - targets: ["homelab-traefik:8080"]
       """}
    ]
  end

  defp files(:dashboards, hosts) do
    [
      {"datasources/hiab.yaml",
       """
       apiVersion: 1
       prune: true
       datasources:
         - name: HIAB metrics
           uid: hiab-metrics
           type: victoriametrics-metrics-datasource
           access: proxy
           url: #{url(:metrics, hosts)}
         - name: HIAB logs
           uid: hiab-logs
           type: victoriametrics-logs-datasource
           access: proxy
           url: #{url(:logs, hosts)}
         - name: HIAB traces
           uid: hiab-traces
           type: jaeger
           access: proxy
           url: #{url(:traces, hosts)}/select/jaeger
       """}
    ]
  end

  defp files(_role, _hosts), do: []
end
