defmodule Homelab.Services.MetricsCollector do
  @moduledoc """
  GenServer that polls Homelab.System.Metrics.collect/0 every 10 seconds,
  broadcasts via Phoenix.PubSub on topic "metrics:update", stores the latest
  metrics in state for retrieval via get_latest/0, and persists each snapshot
  into the `metric_samples` time-series table (Homelab.Telemetry) so the UI can
  render trends. Old samples are pruned on a slow schedule.

  A snapshot carries Traefik's scrape under `:traefik`, or, when the scrape
  failed, the reason under `:traefik_error` instead.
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

  @impl true
  def init(_opts) do
    schedule_poll()
    schedule_prune()
    {:ok, nil}
  end

  @impl true
  def handle_info(:poll, _state) do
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
    persist_snapshot(combined)
    Phoenix.PubSub.broadcast(Homelab.PubSub, "metrics:update", {:metrics, combined})
    schedule_poll()
    {:noreply, combined}
  end

  def handle_info(:prune, state) do
    # Retention is best-effort; a DB hiccup must not take the collector down.
    try do
      {deleted, _} = Telemetry.prune()
      if deleted > 0, do: Logger.debug("MetricsCollector pruned #{deleted} old metric samples")
    rescue
      e -> Logger.warning("MetricsCollector prune failed: #{Exception.message(e)}")
    end

    schedule_prune()
    {:noreply, state}
  end

  @impl true
  def handle_call(:get_latest, _from, state) do
    {:reply, state, state}
  end

  # Persisting is best-effort: the live PubSub broadcast already went out, so a
  # transient DB error just means one missing sample, never a crashed collector.
  #
  # The exception type is logged alongside the message because the two failure
  # kinds need different responses: a Postgrex or connection error clears on its
  # own, while an ownership/configuration error (the collector running with no
  # sandbox owner, or against an unstarted repo) drops every future sample until
  # someone changes the wiring, and reads identically otherwise.
  defp persist_snapshot(combined) do
    try do
      Telemetry.record_snapshot(combined)
    rescue
      e ->
        Logger.warning(
          "MetricsCollector failed to persist snapshot: " <>
            "#{inspect(e.__struct__)}: #{Exception.message(e)}"
        )
    end
  end

  defp schedule_poll do
    Process.send_after(self(), :poll, @poll_interval)
  end

  defp schedule_prune do
    Process.send_after(self(), :prune, @prune_interval)
  end
end
