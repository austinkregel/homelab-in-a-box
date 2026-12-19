defmodule Homelab.Observability.Exporter do
  @moduledoc """
  The OTLP exporter of one signal, wrapped so that a failing export is reported.

  The SDK's own OTLP exporters log a failed export at info level, on every export
  attempt, without naming the signal or the URL. This module delegates the export to
  the SDK's exporter for its signal and logs, at error level, the moment that signal's
  exports start failing, and once more when they succeed again. It says nothing in
  between, so an endpoint that is down for an hour logs two lines, not hundreds.

  Configured as `{#{inspect(__MODULE__)}, %{signal: signal, url: url}}` wherever the
  SDK takes an exporter: the batch span processor, the metric reader and the log
  handler. They all call `export/3` with their own batch.
  """

  require Logger

  @inner %{
    traces: :otel_exporter_traces_otlp,
    metrics: :otel_exporter_metrics_otlp,
    logs: :otel_exporter_logs_otlp
  }

  @doc false
  # The SDK catches an exporter whose init raises, logs why at debug level only, and
  # stops exporting that signal; the error logged here is what makes that visible. The
  # stacktrace is left out because the SDK's own report leaves it out too: its
  # arguments carry the exporter's configuration.
  def init(%{signal: signal, url: url} = opts) when is_map_key(@inner, signal) do
    inner = Map.get(opts, :inner, Map.fetch!(@inner, signal))

    case inner.init(Map.drop(opts, [:signal, :url, :inner])) do
      {:ok, inner_state} ->
        {:ok, %{signal: signal, url: url, inner: inner, inner_state: inner_state}}

      other ->
        other
    end
  catch
    kind, reason ->
      Logger.error(
        "OpenTelemetry #{signal} exporter for #{url} failed to start, so #{signal} are " <>
          "not exported: " <> Exception.format_banner(kind, reason)
      )

      :persistent_term.put({__MODULE__, signal, url}, :failing)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc false
  def export(batch, resource, %{signal: signal, url: url, inner: inner, inner_state: state}) do
    result = inner.export(batch, resource, state)
    record(signal, url, if(result in [:ok, :success], do: :ok, else: :failing))
    result
  catch
    kind, reason ->
      record(signal, url, :failing)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc false
  def shutdown(%{inner: inner, inner_state: state}), do: inner.shutdown(state)

  @doc """
  The last recorded outcome of `signal`'s exports to `url`: `:ok`, `:failing`, or `nil`
  before the first export.
  """
  def status(signal, url), do: :persistent_term.get({__MODULE__, signal, url}, nil)

  @doc false
  def reset_status(signal, url) do
    :persistent_term.erase({__MODULE__, signal, url})
    :ok
  end

  # Only a change of outcome is written: `:persistent_term.put/2` is cheap to read and
  # expensive to write, and an unchanged outcome is the common case.
  defp record(signal, url, outcome) do
    previous = status(signal, url)

    if outcome != previous do
      :persistent_term.put({__MODULE__, signal, url}, outcome)
      report(signal, url, previous, outcome)
    end

    :ok
  end

  defp report(signal, url, _previous, :failing) do
    Logger.error(
      "OpenTelemetry #{signal} export to #{url} is failing; nothing more is logged " <>
        "until it succeeds again. The exporter's last info-level line has the reason."
    )
  end

  # Warning rather than info so that it is exported over OTLP alongside the error it
  # ends: the log handler ships warning and above.
  defp report(signal, url, :failing, :ok) do
    Logger.warning("OpenTelemetry #{signal} export to #{url} is succeeding again.")
  end

  defp report(_signal, _url, nil, :ok), do: :ok
end
