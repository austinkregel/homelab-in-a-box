defmodule HomelabWeb.DeploymentTrafficTabTest do
  @moduledoc """
  The Traffic tab of the deployment page: its header, the window figures and their
  charts, the lifetime counters, the routes table, and the states it has no data for.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  setup :set_mox_global
  setup :verify_on_exit!

  @domain "traffictab.homelab.local"
  @service "traffictab-homelab-local@docker"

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

    {:ok, tenant: insert(:tenant), bypass: bypass}
  end

  defp serve_metrics(bypass, body) do
    Bypass.stub(bypass, "GET", "/metrics", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.resp(200, body)
    end)
  end

  defp scrape(service) do
    """
    traefik_service_requests_total{code="200",method="GET",protocol="http",service="#{service}"} 1200
    traefik_service_requests_total{code="304",method="GET",protocol="http",service="#{service}"} 40
    traefik_service_requests_total{code="404",method="POST",protocol="http",service="#{service}"} 6
    traefik_service_requests_total{code="503",method="GET",protocol="http",service="#{service}"} 4
    traefik_service_requests_total{code="0",method="GET",protocol="websocket",service="#{service}"} 2
    traefik_service_responses_bytes_total{code="200",method="GET",protocol="http",service="#{service}"} 2097152
    traefik_service_request_duration_seconds_bucket{code="200",method="GET",protocol="http",service="#{service}",le="0.1"} 1000
    traefik_service_request_duration_seconds_bucket{code="200",method="GET",protocol="http",service="#{service}",le="0.3"} 1200
    traefik_service_request_duration_seconds_bucket{code="200",method="GET",protocol="http",service="#{service}",le="+Inf"} 1200
    traefik_service_request_duration_seconds_sum{code="200",method="GET",protocol="http",service="#{service}"} 60.0
    traefik_service_request_duration_seconds_count{code="200",method="GET",protocol="http",service="#{service}"} 1200
    """
  end

  # Three samples ten seconds apart, ending a minute ago: two intervals of the window.
  # Whole seconds, so the span written on the page can be computed here exactly.
  defp record_samples do
    base = DateTime.utc_now() |> DateTime.add(-80, :second) |> DateTime.truncate(:second)
    base = %{base | microsecond: {0, 6}}

    samples = [
      {0, 1000, 10, 1_000_000, 50_000},
      {10, 1030, 12, 1_600_000, 60_000},
      {20, 1060, 13, 2_200_000, 70_000}
    ]

    for {offset, requests, errors, sent, received} <- samples do
      Homelab.Telemetry.record_snapshot(
        %{
          traefik: %{
            @service => %{
              requests_total: requests,
              error_count: errors,
              responses_bytes_total: sent,
              requests_bytes_total: received,
              duration_seconds_sum: requests / 100,
              duration_count: requests
            }
          }
        },
        DateTime.add(base, offset, :second)
      )
    end

    {base, DateTime.add(base, 20, :second)}
  end

  defp template(attrs \\ []), do: insert(:app_template, attrs)

  defp deployment(tenant, template, overrides \\ []) do
    insert(
      :deployment,
      [
        tenant: tenant,
        app_template: template,
        status: :running,
        external_id: "c_traffictab",
        domain: @domain
      ] ++ overrides
    )
  end

  defp open_traffic(conn, deployment) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=traffic")
    view
  end

  # The element's text with one space between the text of neighbouring elements, which
  # the page separates by layout rather than by whitespace ("Per minute" then "180").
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

  defp count_of(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.count()
  end

  describe "header" do
    test "states the domain and the exposure, with no actions", %{
      conn: conn,
      tenant: tenant,
      bypass: bypass
    } do
      serve_metrics(bypass, "")
      view = open_traffic(conn, deployment(tenant, template(exposure_mode: :private)))

      assert text_of(view, "#traffic-header h1") == "Traffic"
      assert text_of(view, "#traffic-domain") == @domain
      assert text_of(view, "#traffic-exposure") == "LAN only"
      refute has_element?(view, "#traffic-header .hl-header-actions")
    end

    test "names each exposure the way the settings do", %{
      conn: conn,
      tenant: tenant,
      bypass: bypass
    } do
      serve_metrics(bypass, "")

      for {mode, label} <- [
            public: "Public",
            sso_protected: "SSO",
            host: "Host ports",
            host_network: "Host network",
            service: "Internal only"
          ] do
        view = open_traffic(conn, deployment(tenant, template(exposure_mode: mode)))
        assert text_of(view, "#traffic-exposure") == label
      end
    end

    test "leaves the domain out when there is none", %{
      conn: conn,
      tenant: tenant,
      bypass: bypass
    } do
      serve_metrics(bypass, "")
      view = open_traffic(conn, deployment(tenant, template(), domain: nil))

      refute has_element?(view, "#traffic-domain")
      assert has_element?(view, "#traffic-exposure")
    end
  end

  describe "with nothing to meter" do
    setup %{bypass: bypass} do
      serve_metrics(bypass, "")
      :ok
    end

    test "a deployment with no domain says so", %{conn: conn, tenant: tenant} do
      view = open_traffic(conn, deployment(tenant, template(), domain: nil))

      assert text_of(view, "#traffic-unavailable strong") ==
               "No domain configured for this deployment."

      refute has_element?(view, "#traffic-window")
      refute has_element?(view, "#traffic-requests")
      refute has_element?(view, "#traffic-response-mix")
    end

    test "a deployment on host ports says the proxy never sees it", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_traffic(conn, deployment(tenant, template(exposure_mode: :host)))

      assert text_of(view, "#traffic-unavailable strong") =~ "not routed through the proxy"
      refute has_element?(view, "#traffic-window")
    end
  end

  describe "before Traefik has reported the route" do
    setup %{conn: conn, tenant: tenant, bypass: bypass} do
      serve_metrics(bypass, "")
      {:ok, view: open_traffic(conn, deployment(tenant, template()))}
    end

    test "shows the window with zeros and no samples", %{view: view} do
      assert text_of(view, "#traffic-range") == "Waiting for the first samples"
      assert text_of(view, "#traffic-requests .hl-metric-value") == "0"
      assert text_of(view, "#traffic-errors .hl-metric-value") == "0"
      assert text_of(view, "#traffic-transferred .hl-metric-value") == "0 B"
      assert text_of(view, "#traffic-requests-chart") == "No samples in this window"
      assert text_of(view, "#traffic-errors-chart") == "No samples in this window"
      assert text_of(view, "#traffic-transferred-chart") == "No samples in this window"
    end

    test "says Traefik has not reported it, in place of the lifetime counters", %{view: view} do
      assert has_element?(view, "#traffic-unseen")
      refute has_element?(view, "#traffic-response-mix")
      refute has_element?(view, "#traffic-routes")
    end
  end

  describe "time range" do
    setup %{bypass: bypass} do
      serve_metrics(bypass, scrape(@service))
      :ok
    end

    test "offers every window and selects the current one", %{conn: conn, tenant: tenant} do
      view = open_traffic(conn, deployment(tenant, template()))

      assert has_element?(view, "#traffic-window[role=tablist][aria-label='Time range']")
      assert has_element?(view, "#traffic-window-30[aria-selected=true]")
      assert has_element?(view, "#traffic-window-180[aria-selected=false]")
      assert has_element?(view, "#traffic-window-1440[aria-selected=false]")
    end

    test "choosing a window selects it", %{conn: conn, tenant: tenant} do
      view = open_traffic(conn, deployment(tenant, template()))

      view |> element("#traffic-window-180") |> render_click()

      assert has_element?(view, "#traffic-window-180[aria-selected=true]")
      assert has_element?(view, "#traffic-window-30[aria-selected=false]")
    end

    test "writes out the span the samples cover", %{conn: conn, tenant: tenant} do
      {first, last} = record_samples()
      view = open_traffic(conn, deployment(tenant, template()))

      expected =
        "#{Calendar.strftime(first, "%b %-d, %H:%M")} – " <>
          "#{Calendar.strftime(last, "%b %-d, %H:%M")} UTC"

      assert text_of(view, "#traffic-range") == expected
    end
  end

  describe "window figures" do
    setup %{conn: conn, tenant: tenant, bypass: bypass} do
      serve_metrics(bypass, scrape(@service))
      record_samples()
      {:ok, view: open_traffic(conn, deployment(tenant, template()))}
    end

    test "the Requests card totals the window with its rate and response time", %{view: view} do
      assert text_of(view, "#traffic-requests h3") == "Requests"
      assert text_of(view, "#traffic-requests .hl-metric-value") == "60"
      # 60 requests over the 20 seconds the samples cover.
      assert text_of(view, "#traffic-requests .hl-figures") ==
               "Per minute 180 Average response 10 ms"
    end

    test "the Requests chart draws one bar per interval with its values in a tip", %{
      view: view
    } do
      assert has_element?(view, "#traffic-requests-chart svg[role=img]")
      assert count_of(view, "#traffic-requests-chart .group") == 2
      assert count_of(view, "#traffic-requests-chart .group .opacity-55") == 2

      assert count_of(view, "#traffic-requests-chart .group .group-hover\\:opacity-100") == 2

      # 30 requests and 2 then 1 errors per 10 seconds.
      assert text_of(view, "#traffic-requests-chart .group:first-child .hl-tip") =~
               "Requests per minute 180 Errors per minute 12"

      assert text_of(view, "#traffic-requests-chart .group:last-child .hl-tip") =~
               "Requests per minute 180 Errors per minute 6"
    end

    test "the Errors card counts 4xx and 5xx responses with their rate", %{view: view} do
      assert text_of(view, "#traffic-errors .hl-metric-value") == "3"
      assert text_of(view, "#traffic-errors .hl-figures") == "Rate 5%"
      assert count_of(view, "#traffic-errors-chart .group") == 2

      assert text_of(view, "#traffic-errors .hl-metric-foot") ==
               "Responses with a 4xx or 5xx code"
    end

    test "the Data sent card totals bytes out and in, with a line chart", %{view: view} do
      assert text_of(view, "#traffic-transferred h3") == "Data sent"
      assert text_of(view, "#traffic-transferred .hl-metric-value") == "1.1 MB"
      assert text_of(view, "#traffic-transferred .hl-figures") == "Received 19.5 KB"
      assert has_element?(view, "#traffic-transferred-chart svg path")
    end
  end

  describe "what the Requests card counts" do
    setup %{bypass: bypass} do
      serve_metrics(bypass, scrape(@service))
      :ok
    end

    test "names the host ports that bypass the proxy", %{conn: conn, tenant: tenant} do
      ports = [
        %{"internal" => "8080", "external" => "18080", "published" => true, "role" => "web"},
        %{
          "internal" => "22",
          "external" => "2222",
          "published" => true,
          "host_ip" => "127.0.0.1"
        }
      ]

      view =
        open_traffic(
          conn,
          deployment(tenant, template(exposure_mode: :public), ports_override: ports)
        )

      assert text_of(view, "#traffic-proxy-only") ==
               "Through the proxy only · 18080/tcp, 127.0.0.1:2222/tcp are not counted"
    end

    test "leaves out a guarded port the protected deployment never binds", %{
      conn: conn,
      tenant: tenant
    } do
      ports = [
        %{"internal" => "8080", "external" => "8080", "published" => true, "role" => "web"}
      ]

      view =
        open_traffic(
          conn,
          deployment(tenant, template(exposure_mode: :private), ports_override: ports)
        )

      refute has_element?(view, "#traffic-proxy-only")
      refute has_element?(view, "#traffic-requests .hl-metric-foot")
    end

    test "says nothing when no port is published", %{conn: conn, tenant: tenant} do
      view = open_traffic(conn, deployment(tenant, template(exposure_mode: :public)))

      refute has_element?(view, "#traffic-proxy-only")
    end
  end

  describe "since Traefik last restarted" do
    setup %{conn: conn, tenant: tenant, bypass: bypass} do
      serve_metrics(bypass, scrape(@service))
      {:ok, view: open_traffic(conn, deployment(tenant, template()))}
    end

    test "heads the lifetime counters with their total", %{view: view} do
      assert text_of(view, "#traffic-lifetime-heading h2") == "Since Traefik last restarted"
      assert text_of(view, "#traffic-lifetime-total") == "1.3K requests"
    end

    test "lists each status code in its tone, upgraded connections by name", %{view: view} do
      assert text_of(view, "#traffic-status-200") == "200 1.2K"
      assert has_element?(view, "#traffic-status-200 .hl-state.hl-ink-success")
      assert has_element?(view, "#traffic-status-304 .hl-state.hl-ink-info")
      assert has_element?(view, "#traffic-status-404 .hl-state.hl-ink-warning")
      assert has_element?(view, "#traffic-status-503 .hl-state.hl-ink-error")
      assert text_of(view, "#traffic-status-0") == "Upgraded 2"
      assert has_element?(view, "#traffic-status-0 .hl-state.hl-ink-subtle")
      assert has_element?(view, "#traffic-responses #traffic-status-200:nth-child(2)")
      assert has_element?(view, "#traffic-responses #traffic-status-0:last-child")
    end

    test "lists the response time bands with the lifetime average", %{view: view} do
      assert text_of(view, "#traffic-latency .hl-kv-head") =~ "Response time"
      assert text_of(view, "#traffic-latency .hl-kv-aside") == "Average 50 ms"
      assert count_of(view, "#traffic-latency .hl-kv-row") == 3
      assert text_of(view, "#traffic-latency .hl-kv-row:nth-child(2)") == "< 100ms 1.0K"
    end

    test "lists methods and protocols by count", %{view: view} do
      assert text_of(view, "#traffic-method-GET") == "GET 1.2K"
      assert text_of(view, "#traffic-method-POST") == "POST 6"
      assert text_of(view, "#traffic-protocols") =~ "HTTP 1.3K"
      assert text_of(view, "#traffic-protocols") =~ "WebSocket 2"
    end
  end

  describe "routes" do
    test "a deployment on two hosts lists each router", %{
      conn: conn,
      tenant: tenant,
      bypass: bypass
    } do
      serve_metrics(bypass, scrape(@service) <> scrape("alias-homelab-local@docker"))

      view =
        open_traffic(
          conn,
          deployment(tenant, template(), additional_domains: [%{"host" => "alias.homelab.local"}])
        )

      assert text_of(view, "#traffic-routes-heading h2") == "Routes"
      assert count_of(view, "#traffic-routes tr") == 2
      assert text_of(view, "#traffic-route-traffictab-homelab-local") =~ "Host"
      assert text_of(view, "#traffic-route-alias-homelab-local") =~ "Alias"
      assert text_of(view, "#traffic-route-alias-homelab-local") =~ "alias-homelab-local@docker"
    end
  end
end
