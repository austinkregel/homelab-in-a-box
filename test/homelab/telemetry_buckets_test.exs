defmodule Homelab.TelemetryBucketsTest do
  @moduledoc """
  `bucketed_series/1` and `bucketed_delta_series/1`: a whole window, however long, cut
  into time buckets that say what they hold.
  """
  use Homelab.DataCase, async: true

  alias Homelab.Repo
  alias Homelab.Telemetry
  alias Homelab.Telemetry.Sample

  defp row(at, value, metric \\ "cpu_percent", source \\ "host", subject \\ nil) do
    %{recorded_at: at, source: source, subject: subject, metric: metric, value: value}
  end

  # A time `seconds` after the start of a 60-second bucket that ended at least ten
  # minutes ago, in whole seconds.
  defp bucket_start do
    now = DateTime.to_unix(DateTime.utc_now())
    start = div(now - 600, 60) * 60
    fn seconds -> DateTime.from_unix!(start + seconds) |> Map.put(:microsecond, {0, 6}) end
  end

  describe "bucketed_series/1" do
    test "averages each bucket and keeps its min, max, newest value and span" do
      at = bucket_start()

      Repo.insert_all(Sample, [
        row(at.(0), 10.0),
        row(at.(20), 40.0),
        row(at.(40), 25.0),
        row(at.(60), 5.0)
      ])

      # 30 minutes over 30 points: 60-second buckets.
      assert [first, second] =
               Telemetry.bucketed_series(
                 source: "host",
                 metric: "cpu_percent",
                 minutes: 30,
                 points: 30
               )

      assert first.value == 25.0
      assert first.min == 10.0
      assert first.max == 40.0
      assert first.last == 25.0
      assert first.samples == 3
      assert first.first_at == at.(0)
      assert first.recorded_at == at.(40)

      assert second.value == 5.0
      assert second.samples == 1
      assert second.recorded_at == at.(60)
    end

    test "keeps the window's oldest sample and leaves out what is older" do
      now = DateTime.utc_now()
      inside = DateTime.add(now, -(2 * 3600 + 50 * 60), :second)
      outside = DateTime.add(now, -(3 * 3600 + 10 * 60), :second)
      recent = for i <- 1..500, do: row(DateTime.add(now, -i * 10, :second), 10.0)
      Repo.insert_all(Sample, [row(outside, 77.0), row(inside, 99.0) | recent])

      points =
        Telemetry.bucketed_series(
          source: "host",
          metric: "cpu_percent",
          minutes: 180,
          points: 240
        )

      assert length(points) <= 241
      assert List.first(points).value == 99.0
      assert Enum.sum(Enum.map(points, & &1.samples)) == 501
      refute Enum.any?(points, &(&1.max == 77.0))
    end

    test "returns one point per sample when the window holds fewer than its points" do
      now = DateTime.utc_now()

      Repo.insert_all(
        Sample,
        for(i <- 1..30, do: row(DateTime.add(now, -i * 10, :second), i * 1.0))
      )

      points =
        Telemetry.bucketed_series(source: "host", metric: "cpu_percent", minutes: 30, points: 240)

      assert length(points) == 30
      assert Enum.all?(points, &(&1.samples == 1))
      assert Enum.map(points, & &1.value) == Enum.map(30..1//-1, &(&1 * 1.0))
    end

    test "reads one subject, and host-wide series only when no subject is given" do
      at = bucket_start()

      Repo.insert_all(Sample, [
        row(at.(0), 50.0, "disk_percent", "host", "disk:/"),
        row(at.(0), 70.0, "disk_percent", "host", "disk:/media"),
        row(at.(0), 90.0, "disk_percent", "host", nil)
      ])

      opts = [source: "host", metric: "disk_percent", minutes: 30, points: 30]

      assert [%{value: 50.0}] = Telemetry.bucketed_series([subject: "disk:/"] ++ opts)
      assert [%{value: 90.0}] = Telemetry.bucketed_series(opts)
    end

    test "requires the number of points" do
      assert_raise KeyError, fn ->
        Telemetry.bucketed_series(source: "host", metric: "cpu_percent", minutes: 30)
      end
    end
  end

  describe "bucketed_delta_series/1" do
    defp counter(at, value), do: row(at, value, "requests_total", "traefik", "app@docker")

    @opts [source: "traefik", subject: "app@docker", metric: "requests_total", minutes: 30]

    test "sums each bucket's increments and the seconds they cover" do
      at = bucket_start()

      Repo.insert_all(Sample, [
        counter(at.(0), 100.0),
        counter(at.(20), 130.0),
        counter(at.(40), 190.0),
        counter(at.(60), 200.0)
      ])

      assert [first, second] = Telemetry.bucketed_delta_series([points: 30] ++ @opts)

      # The sample at 0 is the baseline: the bucket holds the increments ending at 20 and 40.
      assert first.value == 90.0
      assert first.seconds == 40.0
      assert first.samples == 2
      assert first.recorded_at == at.(40)

      assert second.value == 10.0
      assert second.seconds == 20.0
      assert second.bucket == first.bucket + 1
    end

    test "counts a counter restart as zero rather than a negative spike" do
      at = bucket_start()

      Repo.insert_all(Sample, [
        counter(at.(0), 500.0),
        counter(at.(20), 3.0),
        counter(at.(40), 13.0)
      ])

      assert [%{value: 10.0, samples: 2}] = Telemetry.bucketed_delta_series([points: 30] ++ @opts)
    end

    test "totals the same as the unbucketed deltas over the same window" do
      now = DateTime.utc_now()

      Repo.insert_all(
        Sample,
        for(i <- 1..170, do: counter(DateTime.add(now, -i * 10, :second), 1000.0 - i * i / 10))
      )

      bucketed = Telemetry.bucketed_delta_series([points: 20] ++ @opts)
      raw = Telemetry.delta_series(@opts)

      assert length(bucketed) <= 21
      assert_in_delta Telemetry.delta_total(bucketed), Telemetry.delta_total(raw), 1.0e-6
      assert Enum.sum(Enum.map(bucketed, & &1.samples)) == length(raw)
    end
  end
end
