defmodule Homelab.Observability do
  @moduledoc """
  Exports HIAB's own traces, metrics and logs over OTLP (HTTP/protobuf).

  Each signal is exported only when it has an endpoint. The endpoints come from the
  standard OpenTelemetry variables:

    * `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`, `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT` and
      `OTEL_EXPORTER_OTLP_LOGS_ENDPOINT` are used exactly as given. VictoriaTraces takes
      traces at `/insert/opentelemetry/v1/traces`, VictoriaMetrics metrics at
      `/opentelemetry/v1/metrics` and VictoriaLogs logs at `/insert/opentelemetry/v1/logs`,
      so these are the ones to set for that stack.
    * `OTEL_EXPORTER_OTLP_ENDPOINT` is the base for every signal that has no endpoint of
      its own: `v1/traces`, `v1/metrics` or `v1/logs` is appended to its path, as the
      OpenTelemetry specification says.

  With none of them set nothing is exported and the OpenTelemetry SDK is not started.
  This is HIAB's choice to make: the SDK itself exports to `http://localhost:4318`
  when it is started without an endpoint.

  The SDK applications are `runtime: false` dependencies (see `mix.exs`), so `start/1`
  is what starts them, with the configuration it derives here, before the supervision
  tree starts. A changed endpoint takes effect when HIAB restarts.

  Metrics are exported with cumulative temporality, which is what VictoriaMetrics
  expects; the SDK's default for counters and histograms is delta. Logs at `:warning`
  and above are exported, after `Homelab.Observability.LogMetadata` turns Erlang
  metadata into readable strings. Logging to stdout is unchanged.

  Export failures are logged by `Homelab.Observability.Exporter`: once at error level
  when a signal starts failing, and once when it recovers.
  """

  require Logger

  alias Homelab.CrashReports
  alias Homelab.Observability.Exporter
  alias Homelab.Observability.LogMetadata

  @signals [:traces, :metrics, :logs]

  @service_name "homelab-in-a-box"

  @log_handler_id :homelab_otlp_logs

  @metric_export_interval_ms 15_000

  @typedoc "The OTLP endpoint of each signal, or nil when that signal is not exported."
  @type config :: %{traces: String.t() | nil, metrics: String.t() | nil, logs: String.t() | nil}

  @doc "The `service.name` HIAB reports under unless `OTEL_SERVICE_NAME` says otherwise."
  def service_name, do: @service_name

  @doc """
  Reads each signal's endpoint from `env`, a map of environment variables.

  Raises `ArgumentError` when a set variable is not an absolute http(s) URL with a host,
  so a mistyped endpoint stops the boot instead of exporting nowhere.
  """
  @spec config_from_env(%{optional(String.t()) => String.t()}) :: config()
  def config_from_env(env \\ System.get_env()) do
    base = env_url(env, "OTEL_EXPORTER_OTLP_ENDPOINT")

    Map.new(@signals, fn signal ->
      var = "OTEL_EXPORTER_OTLP_#{signal |> Atom.to_string() |> String.upcase()}_ENDPOINT"

      url =
        case env_url(env, var) do
          nil when is_binary(base) -> append_signal_path(base, signal)
          url -> url
        end

      {signal, url}
    end)
  end

  defp env_url(env, var) do
    case Map.get(env, var) do
      nil -> nil
      "" -> nil
      value -> validate_url!(var, value)
    end
  end

  defp validate_url!(var, value) do
    case URI.new(value) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        value

      _ ->
        raise ArgumentError,
              "#{var} is #{inspect(value)}, which is not an http:// or https:// URL with " <>
                "a host. Set it to the full OTLP/HTTP URL, or unset it to not export."
    end
  end

  defp append_signal_path(base, signal) do
    uri = URI.parse(base)
    path = String.trim_trailing(uri.path || "", "/") <> "/v1/#{signal}"
    URI.to_string(%{uri | path: path})
  end

  @doc "Whether `config` exports anything at all."
  @spec enabled?(config()) :: boolean()
  def enabled?(config), do: Enum.any?(@signals, &is_binary(Map.get(config, &1)))

  @doc """
  The configuration `start/1` applied, or every signal off when it has not run.
  """
  @spec current() :: config()
  def current do
    Application.get_env(:homelab, __MODULE__, Map.new(@signals, &{&1, nil}))
  end

  @doc """
  Starts the OpenTelemetry SDK for the signals `config` gives an endpoint, and
  attaches the instrumentation libraries when traces are exported.

  Returns `:ok`, and does nothing when no signal has an endpoint. Raises when the SDK
  does not start or the log handler is refused, so HIAB does not boot believing it is
  exporting.
  """
  @spec start(config()) :: :ok
  def start(config) do
    Application.put_env(:homelab, __MODULE__, config)

    if enabled?(config) do
      unset_blank_variables()
      configure_sdk(config)
      # The OTLP exporters need `opentelemetry_exporter` (and the `inets` it brings)
      # running before the SDK initialises them; they crash on init without it.
      ensure_started!(:opentelemetry_exporter)
      ensure_started!(:opentelemetry)

      if config.metrics || config.logs do
        ensure_started!(:opentelemetry_experimental)
      end

      if config.logs, do: add_log_handler!(config.logs)
      if config.traces, do: setup_instrumentation()

      Logger.info(
        "OpenTelemetry export: " <>
          Enum.map_join(@signals, ", ", fn signal ->
            "#{signal} → #{Map.get(config, signal) || "off"}"
          end)
      )
    end

    :ok
  end

  # The SDK reads the OTEL_* variables itself, over the configuration given here, and
  # takes an empty endpoint as an endpoint it cannot parse: that signal then exports
  # nowhere. docker-compose.prod.yml passes a variable left out of .env as empty, so an
  # empty one is removed, which is what the OpenTelemetry specification says it means.
  defp unset_blank_variables do
    for {"OTEL_" <> _ = name, ""} <- System.get_env(), do: System.delete_env(name)
    :ok
  end

  defp configure_sdk(config) do
    Application.put_env(:opentelemetry, :span_processor, :batch)

    Application.put_env(
      :opentelemetry,
      :sampler,
      {:parent_based, %{root: {Homelab.Observability.RootSampler, %{}}}}
    )

    Application.put_env(
      :opentelemetry,
      :traces_exporter,
      exporter(:traces, config.traces)
    )

    Application.put_env(:opentelemetry, :resource,
      service: [name: @service_name, version: version()]
    )

    if config.traces,
      do: Application.put_env(:opentelemetry_exporter, :otlp_traces_endpoint, config.traces)

    if config.metrics,
      do: Application.put_env(:opentelemetry_experimental, :otlp_metrics_endpoint, config.metrics)

    if config.logs,
      do: Application.put_env(:opentelemetry_experimental, :otlp_logs_endpoint, config.logs)

    Application.put_env(:opentelemetry_experimental, :readers, readers(config.metrics))
  end

  defp exporter(_signal, nil), do: :none
  defp exporter(signal, url), do: {Exporter, %{signal: signal, url: url}}

  defp readers(nil), do: []

  defp readers(url) do
    [
      %{
        module: :otel_metric_reader,
        config: %{
          export_interval_ms: @metric_export_interval_ms,
          exporter: exporter(:metrics, url),
          default_temporality_mapping: cumulative_temporality()
        }
      }
    ]
  end

  @doc false
  # Every instrument kind reported as cumulative. VictoriaMetrics works best with
  # cumulative temporality and stores delta points as they come, which `increase/1`
  # and `rate/1` do not read as a counter.
  def cumulative_temporality do
    Map.new(
      [
        :counter,
        :observable_counter,
        :updown_counter,
        :observable_updowncounter,
        :histogram,
        :observable_gauge
      ],
      &{&1, :temporality_cumulative}
    )
  end

  defp ensure_started!(app) do
    case Application.ensure_all_started(app) do
      {:ok, _started} ->
        :ok

      {:error, reason} ->
        raise "OpenTelemetry export is configured but #{app} did not start: #{inspect(reason)}"
    end
  end

  defp add_log_handler!(url) do
    handler_config = %{
      level: :warning,
      exporter: exporter(:logs, url),
      filter_default: :log,
      filters: [otlp_metadata: {&LogMetadata.filter/2, []}]
    }

    case :logger.add_handler(@log_handler_id, :otel_log_handler, handler_config) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "OpenTelemetry log export is configured but its log handler was refused: " <>
                inspect(reason)
    end
  end

  defp setup_instrumentation do
    :ok = OpentelemetryBandit.setup()
    :ok = OpentelemetryPhoenix.setup(adapter: :bandit)
    :ok = OpentelemetryEcto.setup([:homelab, :repo])
    # Oban's plugins (stager, pruner, cron) fire every second; a trace each would bury
    # the jobs' own traces.
    :ok = OpentelemetryOban.setup(plugin: :disabled)

    # A trace carries the exception that ended it.
    :ok =
      CrashReports.cover_telemetry(
        {OpentelemetryBandit, :otel_bandit},
        [:bandit, :request, :exception]
      )

    :ok =
      CrashReports.cover_telemetry(
        {OpentelemetryPhoenix, :live_view},
        [:phoenix, :live_view, :handle_event, :exception]
      )
  end

  @doc "HIAB's own version, as reported in `service.version`."
  def version do
    case Application.spec(:homelab, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end
end
