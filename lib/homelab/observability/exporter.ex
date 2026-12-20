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

  # Where each time is in the array `times/2` returns, in seconds since the epoch. 0 is never.
  @last_sent 1
  @failing_since 2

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
      :atomics.put(times(signal, url), @failing_since, now())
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

  @typedoc """
    * `status` - `:ok`, `:failing`, or nil before the first export
    * `last_sent_at` - when an export last succeeded, or nil
    * `failing_since` - when the failing run began, or nil while it is not failing
  """
  @type delivery :: %{
          status: :ok | :failing | nil,
          last_sent_at: DateTime.t() | nil,
          failing_since: DateTime.t() | nil
        }

  @doc """
  The last recorded outcome of `signal`'s exports to `url`: `:ok`, `:failing`, or `nil`
  before the first export.
  """
  def status(signal, url), do: :persistent_term.get({__MODULE__, signal, url}, nil)

  @doc """
  How `signal`'s exports to `url` are going. The SDK hands an exporter no empty batch of
  traces or logs, so a success is something that arrived.
  """
  @spec delivery(atom(), String.t()) :: delivery()
  def delivery(signal, url) do
    status = status(signal, url)
    times = :persistent_term.get({__MODULE__, :times, signal, url}, nil)

    %{
      status: status,
      last_sent_at: time(times, @last_sent),
      failing_since: if(status == :failing, do: time(times, @failing_since))
    }
  end

  @doc false
  def reset_status(signal, url) do
    :persistent_term.erase({__MODULE__, signal, url})
    :persistent_term.erase({__MODULE__, :times, signal, url})
    :ok
  end

  # Only a change of outcome is written: `:persistent_term.put/2` is cheap to read and
  # expensive to write, and an unchanged outcome is the common case.
  defp record(signal, url, outcome) do
    previous = status(signal, url)
    times = times(signal, url)

    if outcome == :ok, do: :atomics.put(times, @last_sent, now())

    if outcome != previous do
      if outcome == :failing, do: :atomics.put(times, @failing_since, now())
      :persistent_term.put({__MODULE__, signal, url}, outcome)
      report(signal, url, previous, outcome)
    end

    :ok
  end

  # The time of every export is recorded, so it is in an atomics array, whose reference is
  # put in a persistent term once.
  defp times(signal, url) do
    key = {__MODULE__, :times, signal, url}

    case :persistent_term.get(key, nil) do
      nil ->
        times = :atomics.new(2, [])
        :persistent_term.put(key, times)
        times

      times ->
        times
    end
  end

  defp time(nil, _index), do: nil

  defp time(times, index) do
    case :atomics.get(times, index) do
      0 -> nil
      seconds -> DateTime.from_unix!(seconds)
    end
  end

  defp now, do: System.system_time(:second)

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
