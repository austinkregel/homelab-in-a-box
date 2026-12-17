defmodule Homelab.Services.MetricsCollectorHistoryErrorTest do
  @moduledoc """
  A snapshot the collector could not save to the metric history, or a prune that failed,
  is carried in the snapshot it broadcasts and answers with, so the pages that read the
  history can say so; the next poll or prune that succeeds clears it.

  The failure is real: the test renames the `metric_samples` table inside its sandbox
  transaction, which is rolled back with the test.
  """
  # DataCase, not ExUnit.Case: a poll persists from the collector's own process, so it
  # needs the sandbox in shared mode.
  use Homelab.DataCase, async: false

  alias Homelab.Services.MetricsCollector
  alias Homelab.System.TraefikMetrics

  setup do
    bypass = Bypass.open()
    previous = Application.get_env(:homelab, TraefikMetrics)

    Application.put_env(:homelab, TraefikMetrics,
      metrics_url: "http://localhost:#{bypass.port}/metrics"
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, TraefikMetrics, previous),
        else: Application.delete_env(:homelab, TraefikMetrics)
    end)

    Bypass.stub(bypass, "GET", "/metrics", &Plug.Conn.resp(&1, 200, ""))

    Phoenix.PubSub.subscribe(Homelab.PubSub, "metrics:update")
    {:ok, collector: start_supervised!({MetricsCollector, []})}
  end

  defp break_metric_history,
    do: Repo.query!("ALTER TABLE metric_samples RENAME TO metric_samples_unreadable")

  defp mend_metric_history,
    do: Repo.query!("ALTER TABLE metric_samples_unreadable RENAME TO metric_samples")

  # The poll shells out for host metrics before it saves, hence the generous window.
  defp poll(collector) do
    send(collector, :poll)
    assert_receive {:metrics, snapshot}, 15_000
    snapshot
  end

  test "a snapshot that could not be saved says why, until one is saved", %{
    collector: collector
  } do
    break_metric_history()

    snapshot = poll(collector)

    assert snapshot.history_error =~ "Postgrex.Error"
    assert snapshot.history_error =~ "undefined_table"
    assert MetricsCollector.fetch_latest() == {:ok, snapshot}

    mend_metric_history()

    snapshot = poll(collector)
    refute Map.has_key?(snapshot, :history_error)
  end

  test "a failed prune is carried by every snapshot until a prune succeeds", %{
    collector: collector
  } do
    break_metric_history()
    send(collector, :prune)
    _ = :sys.get_state(collector)
    mend_metric_history()

    snapshot = poll(collector)
    assert snapshot.prune_error =~ "undefined_table"
    refute Map.has_key?(snapshot, :history_error)

    assert poll(collector).prune_error == snapshot.prune_error

    send(collector, :prune)
    refute Map.has_key?(poll(collector), :prune_error)
  end
end
