defmodule Homelab.Services.MetricsCollector do
  @moduledoc """
  GenServer that polls Homelab.System.Metrics.collect/0 every 10 seconds,
  broadcasts via Phoenix.PubSub on topic "metrics:update", stores the latest
  metrics in state for retrieval via get_latest/0, and persists each snapshot
  into the `metric_samples` time-series table (Homelab.Telemetry) so the UI can
  render trends. Old samples are pruned on a slow schedule.

  A snapshot carries Traefik's scrape under `:traefik`, or, when the scrape
  failed, the reason under `:traefik_error` instead.

  A snapshot also says when the metric history went wrong behind it, as text:
  `:history_error` when it could not be saved, so every chart and window figure read
  from the history stops at the last snapshot saved, and `:prune_error` while the last
  attempt to delete samples older than the retention window failed. Both are left out
  when the step succeeded.
  """

  use GenServer

  require Logger

  alias Homelab.Telemetry

  @poll_interval :timer.seconds(10)
  @prune_interval :timer.hours(1)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns the latest collected metrics. Blocks until available.
  """
  def get_latest do
    GenServer.call(__MODULE__, :get_latest)
  end

  @doc """
  The latest snapshot as `{:ok, snapshot}`, `{:ok, nil}` before the first poll has
  finished, or `{:error, reason}` when the collector could not answer: `:noproc` when
  it is not running, `:timeout` when it did not answer in time, or the reason it
  stopped while answering. `error_message/1` says which, for people.
  """
  def fetch_latest do
    {:ok, get_latest()}
  catch
    :exit, {reason, {GenServer, :call, _args}} -> {:error, reason}
  end

  @doc "Why `fetch_latest/0` got no answer, in a sentence."
  def error_message(:noproc), do: "The metrics collector is not running."

  def error_message(:timeout),
    do: "The metrics collector did not answer within 5 seconds."

  def error_message(reason),
    do: "The metrics collector stopped while answering: #{Exception.format_exit(reason)}"

  # `latest` is the last snapshot broadcast, nil before the first poll; `prune_error` is
  # why the last prune failed, nil once one succeeds.
  @impl true
  def init(_opts) do
    schedule_poll()
    schedule_prune()
    {:ok, %{latest: nil, prune_error: nil}}
  end

  @impl true
  def handle_info(:poll, state) do
    metrics = Homelab.System.Metrics.collect()

    # A failed scrape leaves `:traefik` out and says why under `:traefik_error`, so no
    # reader takes it for a Traefik that has served nothing.
    combined =
      case Homelab.System.TraefikMetrics.collect() do
        {:ok, data} -> Map.put(metrics, :traefik, data)
        {:error, reason} -> Map.put(metrics, :traefik_error, reason)
      end

    # Persist before broadcasting so a subscriber that reloads series on the
    # broadcast sees this tick's sample already written.
    snapshot =
      combined
      |> put_error(:history_error, persist_snapshot(combined))
      |> put_error(:prune_error, state.prune_error)

    Phoenix.PubSub.broadcast(Homelab.PubSub, "metrics:update", {:metrics, snapshot})
    schedule_poll()
    {:noreply, %{state | latest: snapshot}}
  end

  def handle_info(:prune, state) do
    prune_error =
      try do
        {deleted, _} = Telemetry.prune()
        if deleted > 0, do: Logger.debug("MetricsCollector pruned #{deleted} old metric samples")
        nil
      rescue
        e ->
          message = describe(e)
          Logger.warning("MetricsCollector prune failed: #{message}")
          message
      end

    schedule_prune()
    {:noreply, %{state | prune_error: prune_error}}
  end

  @impl true
  def handle_call(:get_latest, _from, state) do
    {:reply, state.latest, state}
  end

  # A failed save does not stop the collector: the live snapshot is still broadcast, and
  # it carries the failure so the pages that read the history say theirs has stopped.
  # Returns nil once saved, or why it was not.
  #
  # The exception type is kept alongside the message because the two failure kinds
  # need different responses: a Postgrex or connection error clears on its own, while an
  # ownership/configuration error (the collector running with no sandbox owner, or
  # against an unstarted repo) drops every future sample until someone changes the
  # wiring, and reads identically otherwise.
  defp persist_snapshot(combined) do
    Telemetry.record_snapshot(combined)
    nil
  rescue
    e ->
      message = describe(e)
      Logger.warning("MetricsCollector failed to persist snapshot: #{message}")
      message
  end

  defp describe(exception),
    do: "#{inspect(exception.__struct__)}: #{Exception.message(exception)}"

  defp put_error(snapshot, _key, nil), do: snapshot
  defp put_error(snapshot, key, message), do: Map.put(snapshot, key, message)

  defp schedule_poll do
    Process.send_after(self(), :poll, @poll_interval)
  end

  defp schedule_prune do
    Process.send_after(self(), :prune, @prune_interval)
  end
end
