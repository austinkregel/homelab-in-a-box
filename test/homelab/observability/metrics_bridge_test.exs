defmodule Homelab.Observability.MetricsBridgeTest do
  @moduledoc """
  The bridge against the real metrics SDK, in a peer node (see `Homelab.Test.OtelPeer`),
  read back from what the SDK's metric reader exports. The definitions are
  `Homelab.Test.OtelMetricsHarness.metrics/0` and `observations/0`.
  """
  use ExUnit.Case, async: true

  alias Homelab.Test.{OtelMetricsHarness, OtelPeer}

  setup do
    peer = OtelPeer.start!()
    :ok = OtelPeer.call(peer, OtelMetricsHarness, :start!, [])
    %{peer: peer}
  end

  defp emit(peer, event, measurements, metadata),
    do: :ok = OtelPeer.call(peer, :telemetry, :execute, [event, measurements, metadata])

  defp collect(peer), do: OtelPeer.call(peer, OtelMetricsHarness, :collect, [])

  defp metric(metrics, name) do
    Enum.find(metrics, &(&1.name == name)) ||
      flunk("#{name} was not exported; exported: #{inspect(Enum.map(metrics, & &1.name))}")
  end

  defp by_attributes(%{points: points}),
    do: Map.new(points, fn point -> {point.attributes, Map.drop(point, [:attributes])} end)

  test "a counter counts each event under its tags, cumulatively", %{peer: peer} do
    emit(peer, [:test, :job, :finished], %{}, %{status: :failed, id: 1})
    emit(peer, [:test, :job, :finished], %{}, %{status: :failed, id: 2})
    emit(peer, [:test, :job, :finished], %{}, %{status: :completed, id: 3})

    first = metric(collect(peer), :"test.job.finished")
    assert %{kind: :sum, monotonic: true, temporality: :temporality_cumulative} = first

    assert by_attributes(first) == %{
             %{status: :failed} => %{value: 2},
             %{status: :completed} => %{value: 1}
           }

    emit(peer, [:test, :job, :finished], %{}, %{status: :failed, id: 4})

    assert %{%{status: :failed} => %{value: 3}} =
             by_attributes(metric(collect(peer), :"test.job.finished"))
  end

  test "a sum adds the measurement and carries the unit", %{peer: peer} do
    emit(peer, [:test, :bytes], %{size: 100}, %{})
    emit(peer, [:test, :bytes], %{size: 23}, %{})

    sent = metric(collect(peer), :"test.bytes.sent")
    assert sent.unit == :By
    assert by_attributes(sent) == %{%{} => %{value: 123}}
  end

  test "a distribution is a histogram in the converted unit, with its buckets", %{peer: peer} do
    five_ms = System.convert_time_unit(5, :millisecond, :native)
    fifty_ms = System.convert_time_unit(50, :millisecond, :native)

    emit(peer, [:test, :request, :stop], %{duration: five_ms}, %{route: "/apps"})
    emit(peer, [:test, :request, :stop], %{duration: fifty_ms}, %{route: "/apps"})

    duration = metric(collect(peer), :"test.request.duration")
    assert %{kind: :histogram, unit: :ms, temporality: :temporality_cumulative} = duration

    assert %{%{route: "/apps"} => %{count: 2, sum: sum, bounds: [10, 100], buckets: [1, 1, 0]}} =
             by_attributes(duration)

    assert sum == 55
  end

  test "a last value reports the latest measurement for each set of tags", %{peer: peer} do
    emit(peer, [:test, :queue], %{length: 4}, %{queue: "default"})
    emit(peer, [:test, :queue], %{length: 9}, %{queue: "default"})
    emit(peer, [:test, :queue], %{length: 1}, %{queue: "backups"})

    queue = metric(collect(peer), :"test.queue.length")
    assert queue.kind == :gauge

    assert by_attributes(queue) == %{
             %{queue: "default"} => %{value: 9},
             %{queue: "backups"} => %{value: 1}
           }
  end

  test "keep decides whether an event is recorded", %{peer: peer} do
    emit(peer, [:test, :kept], %{}, %{keep?: true})
    emit(peer, [:test, :kept], %{}, %{keep?: false})
    emit(peer, [:test, :kept], %{}, %{})

    assert by_attributes(metric(collect(peer), :"test.kept.only")) == %{%{} => %{value: 1}}
  end

  test "a tag value that is not a scalar is sent as its string form", %{peer: peer} do
    emit(peer, [:test, :tagged], %{}, %{node: ~c"hiab@host", space: "media"})

    assert by_attributes(metric(collect(peer), :"test.tagged")) ==
             %{%{node: "hiab@host", space: "media"} => %{value: 1}}
  end

  test "an event without its measurement records nothing", %{peer: peer} do
    emit(peer, [:test, :bytes], %{other: 1}, %{})
    emit(peer, [:test, :bytes], %{size: 7}, %{})

    assert by_attributes(metric(collect(peer), :"test.bytes.sent")) == %{%{} => %{value: 7}}
  end

  test "an observation reports what its function returns, and a raising one reports nothing",
       %{peer: peer} do
    metrics = collect(peer)

    assert by_attributes(metric(metrics, :"test.observed")) == %{
             %{status: :failed} => %{value: 3},
             %{status: :running} => %{value: 5}
           }

    refute Enum.any?(metrics, &(&1.name == :"test.observed.raising" and &1.points != []))

    assert Enum.any?(OtelPeer.call(peer, OtelMetricsHarness, :logged, []), fn {level, message} ->
             level == :error and
               message =~ "Observing the metric test.observed.raising failed" and
               message =~ "(RuntimeError) collector down"
           end)
  end
end
