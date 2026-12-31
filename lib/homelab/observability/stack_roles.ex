defmodule Homelab.Observability.StackRoles do
  @moduledoc """
  The ten apps of the observability stack: what each one runs, and the configuration
  files HIAB writes for it.

  Nothing here touches Docker or the database. `template/1` is what every install of a
  role shares, `deployment/2` depends on the install, described by a `t:context/0`, and
  `files/3` on the names the members answer to.

  An app that was there before the stack can play a role too. `role_of/1` recognises one,
  and `usable?/1` says whether HIAB uses it or runs its own beside it.

  The members reach each other by their container names on the space's network. Their
  configuration is mounted read-only from a volume of its own, which
  `Homelab.Observability.Stacks` writes.
  """

  alias Homelab.Catalog.Enrichers.DatabaseDetector
  alias Homelab.Docker.ReqClient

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

  # The images that play each role, whichever registry they come from.
  @repositories %{
    "victoriametrics/victoria-metrics" => :metrics,
    "victoriametrics/victoria-logs" => :logs,
    "victoriametrics/victoria-traces" => :traces,
    "victoriametrics/vmauth" => :query_router,
    "prom/alertmanager" => :alerts,
    "prometheus/alertmanager" => :alerts,
    "victoriametrics/vmalert" => :rules,
    "victoriametrics/vmagent" => :scraper,
    "google/cadvisor" => :containers,
    "cadvisor/cadvisor" => :containers,
    "victoriametrics/vlagent" => :log_collector,
    "grafana/grafana" => :dashboards,
    "grafana/grafana-oss" => :dashboards,
    "grafana/grafana-enterprise" => :dashboards
  }

  @config_dir "/etc/hiab"
  @grafana_provisioning "/etc/grafana/provisioning"

  # Grafana's data sources for VictoriaMetrics and VictoriaLogs, and the versions of
  # Grafana and VictoriaLogs that these releases of them work with.
  @grafana_plugins [
    {"victoriametrics-metrics-datasource", "1.0.3"},
    {"victoriametrics-logs-datasource", "0.36.1"}
  ]

  @version_needed %{
    dashboards:
      {">= 11.6.11 and < 12.0.0 or >= 12.0.10 and < 12.1.0 or " <>
         ">= 12.1.7 and < 12.2.0 or >= 12.2.5", "11.6.11, 12.0.10, 12.1.7, 12.2.5 or newer"},
    logs: {">= 1.54.0", "1.54.0 or newer"}
  }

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
    * `retention_days` - how long metrics, logs and traces are kept. Only the apps that
      store them need it
    * `docker_root` - where the daemon keeps its data on the host
    * `grafana_domain` - the address Grafana is opened at, or nil
  """
  @type context :: %{
          hosts: %{atom() => String.t()},
          retention_days: pos_integer() | nil,
          docker_root: String.t(),
          grafana_domain: String.t() | nil
        }

  @doc "Every role, in the order they are deployed. Grafana is last: it reads from the rest."
  def all, do: @roles

  @doc "The role an app running `image` plays, or nil."
  @spec role_of(String.t() | nil) :: atom() | nil
  def role_of(nil), do: nil

  def role_of(image) do
    {repository, _tag} = image |> String.split("@") |> hd() |> ReqClient.split_image_ref()

    Enum.find_value(@repositories, fn {known, role} ->
      if repository == known or String.ends_with?(repository, "/" <> known), do: role
    end)
  end

  @doc """
  Whether HIAB can use an app of this role that somebody else set up. The others read one
  configuration file each, so HIAB runs its own beside theirs.
  """
  def usable?(role), do: role in [:metrics, :logs, :traces, :alerts, :dashboards]

  @doc "The roles this one sends to or reads from, without which it cannot run."
  def needs(:query_router), do: [:metrics, :logs]
  def needs(:rules), do: [:metrics, :query_router, :alerts]
  def needs(:scraper), do: [:metrics, :containers]
  def needs(:log_collector), do: [:logs]
  def needs(:dashboards), do: [:metrics, :logs, :traces]
  def needs(_role), do: []

  @doc """
  What HIAB needs of the version of an app somebody else set up, as a requirement and in
  words, or nil when any will do.
  """
  def version_needed(role), do: @version_needed[role]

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
  The attributes of the role's deployment, besides its space, template and variables.

  The addresses and the retention belong to this install, so they are on the deployment
  rather than on the template.
  """
  def deployment(role, context) do
    role
    |> settings(context)
    |> Map.put(:command_override, command(role, context))
    |> Map.put(:volumes_override, volumes(role, context))
  end

  defp settings(:dashboards, %{grafana_domain: domain}), do: %{domain: domain}
  defp settings(_role, _context), do: %{}

  @doc "The role's variables that can be read in the UI."
  @spec env(atom(), map()) :: %{String.t() => String.t()}
  def env(:dashboards, %{grafana_domain: domain}) do
    url = if domain, do: %{"GF_SERVER_ROOT_URL" => "https://#{domain}"}, else: %{}
    Map.put(url, "GF_PLUGINS_PREINSTALL", grafana_plugins(nil))
  end

  def env(_role, _context), do: %{}

  @doc "The role's variables that are masked in the UI, made for each install."
  @spec secrets(atom()) :: %{String.t() => String.t()}
  def secrets(:dashboards),
    do: %{"GF_SECURITY_ADMIN_PASSWORD" => DatabaseDetector.generate_secret()}

  def secrets(_role), do: %{}

  @doc """
  `GF_PLUGINS_PREINSTALL` with the plugins of HIAB's data sources added to `installed`, its
  value so far. One that is named in it already stays as it is.
  """
  @spec grafana_plugins(String.t() | nil) :: String.t()
  def grafana_plugins(installed) do
    installed = String.split(installed || "", ",", trim: true)
    named = MapSet.new(installed, &(&1 |> String.split("@") |> hd() |> String.trim()))

    added =
      for {plugin, version} <- @grafana_plugins,
          not MapSet.member?(named, plugin),
          do: "#{plugin}@#{version}"

    Enum.join(installed ++ added, ",")
  end

  @doc """
  `command` with the addresses in it those of `hosts`, and the rest of it as it is. For an
  app HIAB made earlier, whose other flags may have been edited since.
  """
  @spec point_at([String.t()] | nil, atom(), %{atom() => String.t()}) :: [String.t()] | nil
  def point_at(command, role, hosts) when role in [:rules, :scraper, :log_collector] do
    made = command(role, %{hosts: hosts})

    case command do
      nil -> made
      command -> Enum.reduce(made, command, &put_address/2)
    end
  end

  def point_at(command, _role, _hosts), do: command

  defp put_address(arg, command) do
    [flag | _] = String.split(arg, "=", parts: 2)

    cond do
      not String.ends_with?(flag, ".url") ->
        command

      index = Enum.find_index(command, &String.starts_with?(&1, flag <> "=")) ->
        List.replace_at(command, index, arg)

      true ->
        command ++ [arg]
    end
  end

  @doc "The role's command line, or nil for the image's own."
  def command(role, %{retention_days: days})
      when role in [:metrics, :logs, :traces] and is_integer(days) do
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
