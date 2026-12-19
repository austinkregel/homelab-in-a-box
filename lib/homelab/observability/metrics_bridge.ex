defmodule Homelab.Observability.MetricsBridge do
  @moduledoc """
  Records `Telemetry.Metrics` definitions as OpenTelemetry instruments, and registers
  observable gauges whose value HIAB reads on demand.

  Each metric becomes one instrument named after the metric (`"phoenix.endpoint.stop.duration"`
  becomes the instrument `:"phoenix.endpoint.stop.duration"`), and a `:telemetry`
  handler records to it whenever the metric's event fires:

    * `counter` → a counter, incremented by 1 per event.
    * `sum` → a counter, incremented by the measurement.
    * `distribution` and `summary` → a histogram. `reporter_options: [buckets: [...]]`
      sets its bucket boundaries; without it the SDK's default boundaries apply.
      OpenTelemetry has no summary, so a summary is exported as a histogram.
    * `last_value` → an observable gauge reporting the last measurement seen for each
      set of tags, kept in an ETS table this process owns and names after itself.

  The metric's `unit` (after `Telemetry.Metrics` has converted the measurement), `tags`,
  `tag_values`, `keep`/`drop` and `description` are honoured. An event whose measurement
  is missing records nothing.

  `observe` entries are `{name, opts, {module, function, args}}`: an observable gauge
  whose callback calls the MFA, which returns `[{value, attributes}]`. A callback that
  raises is logged at error level and reports nothing for that collection; the SDK
  does not guard its callbacks, and a raise there would take the metric reader down
  with every other metric.
  """

  use GenServer

  require Logger

  alias Telemetry.Metrics

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    meter = Keyword.get_lazy(opts, :meter, &default_meter/0)
    metrics = Keyword.fetch!(opts, :metrics)

    table =
      :ets.new(Keyword.get(opts, :name, __MODULE__), [
        :named_table,
        :public,
        :set,
        read_concurrency: true
      ])

    Enum.each(metrics, &create_instrument(&1, meter, table))

    Enum.each(Keyword.get(opts, :observe, []), fn {name, instrument_opts, mfa} ->
      :otel_observable_gauge.create(
        meter,
        name,
        &__MODULE__.observe/1,
        {name, mfa},
        instrument_opts
      )
    end)

    handler_ids =
      metrics
      |> Enum.group_by(& &1.event_name)
      |> Enum.map(fn {event_name, event_metrics} ->
        id = {__MODULE__, self(), event_name}

        :ok =
          :telemetry.attach(id, event_name, &__MODULE__.handle_event/4, %{
            metrics: event_metrics,
            meter: meter,
            table: table
          })

        id
      end)

    {:ok, %{handler_ids: handler_ids}}
  end

  @impl true
  def terminate(_reason, %{handler_ids: handler_ids}) do
    Enum.each(handler_ids, &:telemetry.detach/1)
  end

  defp default_meter do
    scope = :opentelemetry.instrumentation_scope("homelab", Homelab.Observability.version(), "")
    :opentelemetry_experimental.get_meter(scope)
  end

  @doc "The instrument name a metric is recorded under."
  def instrument_name(%{name: name}), do: name |> Enum.join(".") |> String.to_atom()

  defp create_instrument(%Metrics.Counter{} = metric, meter, _table),
    do: :otel_counter.create(meter, instrument_name(metric), instrument_opts(metric))

  defp create_instrument(%Metrics.Sum{} = metric, meter, _table),
    do: :otel_counter.create(meter, instrument_name(metric), instrument_opts(metric))

  defp create_instrument(%type{} = metric, meter, _table)
       when type in [Metrics.Distribution, Metrics.Summary] do
    opts =
      case Keyword.get(metric.reporter_options, :buckets) do
        nil ->
          instrument_opts(metric)

        buckets ->
          Map.put(instrument_opts(metric), :advisory_params, %{
            explicit_bucket_boundaries: buckets
          })
      end

    :otel_histogram.create(meter, instrument_name(metric), opts)
  end

  defp create_instrument(%Metrics.LastValue{} = metric, meter, table) do
    name = instrument_name(metric)

    :otel_observable_gauge.create(
      meter,
      name,
      &__MODULE__.last_values/1,
      {table, name},
      instrument_opts(metric)
    )
  end

  defp instrument_opts(metric) do
    %{unit: unit(metric.unit), description: metric.description || ""}
  end

  # UCUM, the unit codes OpenTelemetry uses.
  defp unit(:unit), do: :"1"
  defp unit(:nanosecond), do: :ns
  defp unit(:microsecond), do: :us
  defp unit(:millisecond), do: :ms
  defp unit(:second), do: :s
  defp unit(:byte), do: :By
  defp unit(:kilobyte), do: :kBy
  defp unit(:megabyte), do: :MBy
  defp unit(other), do: other

  @doc false
  def handle_event(_event, measurements, metadata, %{metrics: metrics, meter: meter, table: table}) do
    Enum.each(metrics, fn metric ->
      with true <- keep?(metric, metadata),
           value when is_number(value) <- measure(metric, measurements, metadata) do
        record(metric, meter, table, value, attributes(metric, metadata))
      end
    end)
  end

  defp keep?(%{keep: nil}, _metadata), do: true
  defp keep?(%{keep: keep}, metadata) when is_function(keep, 1), do: keep.(metadata)

  defp measure(%Metrics.Counter{}, _measurements, _metadata), do: 1

  defp measure(%{measurement: fun}, measurements, _metadata) when is_function(fun, 1),
    do: fun.(measurements)

  defp measure(%{measurement: fun}, measurements, metadata) when is_function(fun, 2),
    do: fun.(measurements, metadata)

  defp measure(%{measurement: key}, measurements, _metadata), do: Map.get(measurements, key)

  defp attributes(metric, metadata) do
    metadata
    |> metric.tag_values.()
    |> Map.take(metric.tags)
    |> Map.new(fn {key, value} -> {key, attribute_value(value)} end)
  end

  defp attribute_value(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_atom(value),
       do: value

  defp attribute_value(value), do: to_string(value)

  defp record(%type{} = metric, meter, _table, value, attributes)
       when type in [Metrics.Counter, Metrics.Sum] do
    :otel_counter.add(
      OpenTelemetry.Ctx.get_current(),
      meter,
      instrument_name(metric),
      value,
      attributes
    )
  end

  defp record(%type{} = metric, meter, _table, value, attributes)
       when type in [Metrics.Distribution, Metrics.Summary] do
    :otel_histogram.record(
      OpenTelemetry.Ctx.get_current(),
      meter,
      instrument_name(metric),
      value,
      attributes
    )
  end

  defp record(%Metrics.LastValue{} = metric, _meter, table, value, attributes) do
    :ets.insert(table, {{instrument_name(metric), attributes}, value})
  end

  # The table is named after the bridge, so a restarted bridge's new table is the one
  # the gauge reads. Between the crash and the restart there is no table, and the gauge
  # reports nothing; the crash itself is logged by the supervisor.
  @doc false
  def last_values({table, name}) do
    for [attributes, value] <- :ets.match(table, {{name, :"$1"}, :"$2"}), do: {value, attributes}
  rescue
    ArgumentError -> []
  end

  @doc false
  def observe({name, {module, function, args}}) do
    apply(module, function, args)
  catch
    kind, reason ->
      Logger.error(
        "Observing the metric #{name} failed, so it reports nothing this time: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      []
  end
end
