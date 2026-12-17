defmodule HomelabWeb.TelemetryWindowTest do
  @moduledoc """
  Each range on the Telemetry page covers the time its label names, however many samples
  that is: a long range is drawn as one bar per time bucket rather than cut to its newest
  samples.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Homelab.Repo
  alias Homelab.Telemetry.Sample

  @snapshot %{
    cpu_percent: 10.0,
    memory_percent: 20.0,
    memory_used: 1_000_000,
    memory_total: 5_000_000,
    docker: %{"Containers" => 1, "ContainersRunning" => 1}
  }

  defp text(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp figures(html, card) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{card} .hl-figures span")
    |> Enum.map(&LazyHTML.text/1)
  end

  # Whole seconds, so the minutes written on the page can be computed here exactly; the
  # column stores microseconds, so the precision is kept.
  defp whole_second_now do
    %{DateTime.truncate(DateTime.utc_now(), :second) | microsecond: {0, 6}}
  end

  defp cpu_row(at, value) do
    %{recorded_at: at, source: "host", subject: nil, metric: "cpu_percent", value: value}
  end

  # Five hundred CPU samples ten seconds apart, ending ten seconds ago: about 83 minutes
  # of the collector's poll, all at 10%. Before them, one sample 2 h 50 min old at 99%
  # and one 3 h 10 min old at 77%.
  defp record_cpu(now) do
    inside = DateTime.add(now, -(2 * 3600 + 50 * 60), :second)
    outside = DateTime.add(now, -(3 * 3600 + 10 * 60), :second)
    recent = for i <- 1..500, do: cpu_row(DateTime.add(now, -i * 10, :second), 10.0)

    Repo.insert_all(Sample, [cpu_row(outside, 77.0), cpu_row(inside, 99.0) | recent])
    {inside, outside}
  end

  defp open_window(conn, minutes) do
    {:ok, view, _html} = live(conn, ~p"/telemetry")
    send(view.pid, {:metrics, @snapshot})
    _ = :sys.get_state(view.pid)
    view |> element("#telemetry-window-#{minutes}") |> render_click()
    view
  end

  test "the 3h range holds a sample 2 h 50 min old and not one 3 h 10 min old", %{conn: conn} do
    now = whole_second_now()
    {inside, _outside} = record_cpu(now)

    html = conn |> open_window(180) |> render()

    assert figures(html, "#telemetry-cpu") == ["Max99.0%", "Min10.0%"]

    assert text(html, "#telemetry-range") =~
             ~r/^#{Regex.escape(Calendar.strftime(inside, "%b %-d, %H:%M"))} – /
  end

  test "the 24h range holds both", %{conn: conn} do
    now = whole_second_now()
    {_inside, outside} = record_cpu(now)

    html = conn |> open_window(1440) |> render()

    assert figures(html, "#telemetry-cpu") == ["Max99.0%", "Min10.0%"]

    assert text(html, "#telemetry-range") =~
             ~r/^#{Regex.escape(Calendar.strftime(outside, "%b %-d, %H:%M"))} – /
  end

  test "the 30m range draws one bar per sample", %{conn: conn} do
    now = whole_second_now()
    record_cpu(now)

    html = conn |> open_window(30) |> render()

    bars = html |> LazyHTML.from_fragment() |> LazyHTML.query("#telemetry-cpu-chart .group")
    # 180 samples ten seconds apart lie within the last 30 minutes.
    assert Enum.count(bars) in 179..180
  end

  test "a long range draws at most 240 bars, each saying it is an average", %{conn: conn} do
    now = whole_second_now()
    record_cpu(now)

    html = conn |> open_window(180) |> render()
    doc = LazyHTML.from_fragment(html)

    bars = LazyHTML.query(doc, "#telemetry-cpu-chart .group")
    assert Enum.count(bars) <= 240
    # The first bar is the lone sample 2 h 50 min old, the second the first bucket of the
    # recent run, which may start mid-bucket. A full 45-second bucket of samples ten
    # seconds apart holds four or five.
    refute text(html, "#telemetry-cpu-chart .group:first-child .hl-tip") =~ "Average"

    assert text(html, "#telemetry-cpu-chart .group:nth-child(3) .hl-tip") =~
             ~r/Average of [45] samples/
  end
end
