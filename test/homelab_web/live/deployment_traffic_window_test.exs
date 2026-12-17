defmodule HomelabWeb.DeploymentTrafficWindowTest do
  @moduledoc """
  Each range on a deployment's Traffic tab covers the time its label names, however many
  samples that is: the window totals count every interval in it, and a long range is
  drawn as one bar per time bucket rather than cut to its newest samples.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Repo
  alias Homelab.Telemetry.Sample

  setup :set_mox_global
  setup :verify_on_exit!

  @domain "windowtab.homelab.local"
  @service "windowtab-homelab-local@docker"

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    bypass = Bypass.open()
    previous = Application.get_env(:homelab, Homelab.System.TraefikMetrics)

    Application.put_env(:homelab, Homelab.System.TraefikMetrics,
      metrics_url: "http://localhost:#{bypass.port}/metrics"
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, Homelab.System.TraefikMetrics, previous),
        else: Application.delete_env(:homelab, Homelab.System.TraefikMetrics)
    end)

    Bypass.stub(bypass, "GET", "/metrics", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.resp(200, "")
    end)

    deployment =
      insert(:deployment,
        tenant: insert(:tenant),
        app_template: insert(:app_template),
        status: :running,
        external_id: "c_windowtab",
        domain: @domain
      )

    {:ok, deployment: deployment}
  end

  # Whole seconds, so the minutes written on the page can be computed here exactly; the
  # column stores microseconds, so the precision is kept.
  defp whole_second_now do
    %{DateTime.truncate(DateTime.utc_now(), :second) | microsecond: {0, 6}}
  end

  defp requests_row(at, value) do
    %{
      recorded_at: at,
      source: "traefik",
      subject: @service,
      metric: "requests_total",
      value: value
    }
  end

  # The requests counter: 0 three hours ten minutes ago, 100 at two hours fifty, then 500
  # samples ten seconds apart ending ten seconds ago, the first at 600 and each one more
  # than the last. The 3h window sees the jump of 500 from the sample 2 h 50 min old plus
  # 499 single requests; the jump of 100 before it belongs to the sample 3 h 10 min old.
  defp record_requests(now) do
    inside = DateTime.add(now, -(2 * 3600 + 50 * 60), :second)
    outside = DateTime.add(now, -(3 * 3600 + 10 * 60), :second)

    recent =
      for i <- 500..1//-1, do: requests_row(DateTime.add(now, -i * 10, :second), 600.0 + 500 - i)

    Repo.insert_all(Sample, [requests_row(outside, 0.0), requests_row(inside, 100.0) | recent])
    {inside, outside}
  end

  defp text_of(view, selector) do
    view
    |> render()
    |> String.replace("<", " <")
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp open_window(conn, deployment, minutes) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=traffic")
    view |> element("#traffic-window-#{minutes}") |> render_click()
    view
  end

  test "the 3h range counts from a sample 2 h 50 min old and not one 3 h 10 min old", %{
    conn: conn,
    deployment: deployment
  } do
    now = whole_second_now()
    {inside, _outside} = record_requests(now)

    view = open_window(conn, deployment, 180)

    assert text_of(view, "#traffic-requests .hl-metric-value") == "999"

    assert text_of(view, "#traffic-range") =~
             ~r/^#{Regex.escape(Calendar.strftime(inside, "%b %-d, %H:%M"))} – /
  end

  test "the 24h range counts from the sample 3 h 10 min old", %{
    conn: conn,
    deployment: deployment
  } do
    now = whole_second_now()
    {_inside, outside} = record_requests(now)

    view = open_window(conn, deployment, 1440)

    assert text_of(view, "#traffic-requests .hl-metric-value") == "1.1K"

    assert text_of(view, "#traffic-range") =~
             ~r/^#{Regex.escape(Calendar.strftime(outside, "%b %-d, %H:%M"))} – /
  end

  test "a long range draws at most 240 bars, each saying it is an average", %{
    conn: conn,
    deployment: deployment
  } do
    now = whole_second_now()
    record_requests(now)

    view = open_window(conn, deployment, 180)

    bars =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#traffic-requests-chart .group")

    assert Enum.count(bars) <= 240

    # An increment belongs to the bucket of the sample that ends it, so the jump from the
    # sample 2 h 50 min old shares the first bar with the start of the recent run, which
    # may start mid-bucket. A full 45-second bucket of samples ten seconds apart holds
    # four or five.
    assert text_of(view, "#traffic-requests-chart .group:nth-child(2) .hl-tip") =~
             ~r/Average of [45] samples/
  end

  test "the 30m range draws one bar per sample, none of them an average", %{
    conn: conn,
    deployment: deployment
  } do
    now = whole_second_now()
    record_requests(now)

    view = open_window(conn, deployment, 30)

    tips =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#traffic-requests-chart .group .hl-tip")
      |> Enum.map(&LazyHTML.text/1)

    # 180 samples ten seconds apart lie within the last 30 minutes; the oldest of them is
    # the baseline for the next.
    assert length(tips) in 178..179
    refute Enum.any?(tips, &(&1 =~ "Average"))
  end
end
