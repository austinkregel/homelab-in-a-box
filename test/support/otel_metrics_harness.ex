defmodule Homelab.Test.OtelMetricsHarness do
  @moduledoc """
  Runs `Homelab.Observability.MetricsBridge` against the real OpenTelemetry metrics SDK,
  inside a `Homelab.Test.OtelPeer`, and reads back what the SDK would export.

  `start!/0` starts the SDK with one cumulative metric reader whose exporter sends every
  metric to a sink process, and a bridge for `metrics/0` and `observations/0`.
  `collect/0` makes the reader collect and returns the metrics as maps. The sink is also
  a `:logger` handler, and `logged/0` returns the messages logged in the peer since.

  The metric definitions live here rather than in the test because their functions
  (`keep`, measurement) must exist in the peer, which only has compiled modules.
  """

  use GenServer

  require Record

  alias Homelab.Observability
  alias Homelab.Observability.MetricsBridge
  alias Telemetry.Metrics

  @hrl "opentelemetry_experimental/include/otel_metrics.hrl"

  Record.defrecordp(:metric, Record.extract(:metric, from_lib: @hrl))
  Record.defrecordp(:sum, Record.extract(:sum, from_lib: @hrl))
  Record.defrecordp(:gauge, Record.extract(:gauge, from_lib: @hrl))
  Record.defrecordp(:histogram, Record.extract(:histogram, from_lib: @hrl))
  Record.defrecordp(:datapoint, Record.extract(:datapoint, from_lib: @hrl))

  Record.defrecordp(
    :histogram_datapoint,
    Record.extract(:histogram_datapoint, from_lib: @hrl)
  )

  @doc "The definitions the bridge under test records."
  def metrics do
    [
      Metrics.counter("test.job.finished", event_name: [:test, :job, :finished], tags: [:status]),
      Metrics.sum("test.bytes.sent",
        event_name: [:test, :bytes],
        measurement: :size,
        unit: :byte
      ),
      Metrics.distribution("test.request.duration",
        event_name: [:test, :request, :stop],
        measurement: :duration,
        unit: {:native, :millisecond},
        tags: [:route],
        reporter_options: [buckets: [10, 100]]
      ),
      Metrics.last_value("test.queue.length",
        event_name: [:test, :queue],
        measurement: :length,
        tags: [:queue]
      ),
      Metrics.counter("test.kept.only",
        event_name: [:test, :kept],
        keep: &Map.get(&1, :keep?, false)
      ),
      Metrics.counter("test.tagged",
        event_name: [:test, :tagged],
        tags: [:node, :space]
      )
    ]
  end

  @doc "The observable gauges the bridge under test registers."
  def observations do
    [
      {:"test.observed", %{unit: :"1", description: "Observed"}, {__MODULE__, :observed, []}},
      {:"test.observed.raising", %{unit: :"1", description: "Raises"},
       {__MODULE__, :observed_raising, []}}
    ]
  end

  @doc false
  def observed, do: [{3, %{status: :failed}}, {5, %{status: :running}}]

  @doc false
  def observed_raising, do: raise("collector down")

  @doc "Starts the SDK, the sink and the bridge in this node. Run it in a peer."
  def start! do
    {:ok, _sink} = GenServer.start(__MODULE__, [], name: __MODULE__)
    :ok = :logger.add_handler(__MODULE__, __MODULE__, %{})

    Application.put_env(:opentelemetry, :traces_exporter, :none)

    Application.put_env(:opentelemetry_experimental, :readers, [
      %{
        module: :otel_metric_reader,
        config: %{
          exporter: {:otel_metric_exporter_pid, {:otel_metric, Process.whereis(__MODULE__)}},
          default_temporality_mapping: Observability.cumulative_temporality()
        }
      }
    ])

    {:ok, _} = Application.ensure_all_started(:opentelemetry_experimental)

    {:ok, _bridge} =
      GenServer.start(MetricsBridge, [metrics: metrics(), observe: observations()],
        name: MetricsBridge
      )

    :ok
  end

  @doc "Makes the reader collect, and returns everything it exported since the last call."
  def collect do
    :ok = :otel_meter_provider.force_flush()
    GenServer.call(__MODULE__, :take)
  end

  @doc "The `{level, message}` of each event logged in this node since the last call."
  def logged, do: GenServer.call(__MODULE__, :take_logged)

  @doc false
  def log(%{level: level, msg: msg}, _config) do
    message =
      case msg do
        {:string, chardata} -> IO.chardata_to_string(chardata)
        {:report, report} -> inspect(report)
        {format, args} -> format |> :io_lib.format(args) |> IO.chardata_to_string()
      end

    GenServer.cast(__MODULE__, {:logged, {level, message}})
  end

  @impl true
  def init(_), do: {:ok, %{metrics: [], logged: []}}

  @impl true
  def handle_info({:otel_metric, metric}, state),
    do: {:noreply, %{state | metrics: [to_map(metric) | state.metrics]}}

  @impl true
  def handle_cast({:logged, entry}, state),
    do: {:noreply, %{state | logged: [entry | state.logged]}}

  @impl true
  def handle_call(:take, _from, state),
    do: {:reply, Enum.reverse(state.metrics), %{state | metrics: []}}

  def handle_call(:take_logged, _from, state),
    do: {:reply, Enum.reverse(state.logged), %{state | logged: []}}

  defp to_map(metric(name: name, unit: unit, description: description, data: data)) do
    Map.merge(%{name: name, unit: unit, description: description}, data_map(data))
  end

  defp data_map(
         sum(datapoints: points, aggregation_temporality: temporality, is_monotonic: mono)
       ),
       do: %{
         kind: :sum,
         temporality: temporality,
         monotonic: mono,
         points: Enum.map(points, &point/1)
       }

  defp data_map(gauge(datapoints: points)),
    do: %{kind: :gauge, points: Enum.map(points, &point/1)}

  defp data_map(histogram(datapoints: points, aggregation_temporality: temporality)),
    do: %{kind: :histogram, temporality: temporality, points: Enum.map(points, &point/1)}

  defp point(datapoint(attributes: attributes, value: value)),
    do: %{attributes: attributes, value: value}

  defp point(
         histogram_datapoint(
           attributes: attributes,
           count: count,
           sum: sum,
           bucket_counts: bucket_counts,
           explicit_bounds: bounds
         )
       ),
       do: %{
         attributes: attributes,
         count: count,
         sum: sum,
         buckets: bucket_counts,
         bounds: bounds
       }
end
