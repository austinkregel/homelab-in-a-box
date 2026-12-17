defmodule HomelabWeb.MetricSourceErrorTest do
  @moduledoc """
  When the metrics collector, Traefik's metrics endpoint or the Docker daemon cannot be
  read, the Telemetry page and a deployment's Traffic tab say so and why, instead of
  showing what they show for a source that has nothing to report yet.

  The test environment does not start the metrics collector, so a page opened without
  `start_supervised!(MetricsCollector)` meets a collector that is not running.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Services.MetricsCollector
  alias Homelab.System.TraefikMetrics
  alias Homelab.Telemetry

  setup :set_mox_global
  setup :verify_on_exit!

  @snapshot %{
    cpu_percent: 42.5,
    memory_percent: 60.0,
    memory_used: 8_000_000_000,
    memory_total: 16_000_000_000,
    disk: [%{mount: "/", total: 100, used: 55, percent: 55.0}],
    docker: %{"Containers" => 12, "ContainersRunning" => 9, "ServerVersion" => "27.0.0"},
    traefik: %{}
  }

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  describe "Telemetry page, metrics collector" do
    test "says the collector is not running instead of waiting for its first snapshot", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/telemetry")

      refute has_element?(view, "#telemetry-waiting")

      assert has_element?(
               view,
               "#telemetry-collector-error",
               "Could not get a snapshot from the metrics collector"
             )

      assert text(view, "#telemetry-collector-error code") ==
               "The metrics collector is not running."
    end

    test "waits while a running collector has no snapshot yet", %{conn: conn} do
      start_supervised!({MetricsCollector, []})

      {:ok, view, _html} = live(conn, ~p"/telemetry")

      assert has_element?(view, "#telemetry-waiting")
      refute has_element?(view, "#telemetry-collector-error")
    end

    test "a snapshot from the collector replaces the error with the metrics", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      assert has_element?(view, "#telemetry-collector-error")

      send(view.pid, {:metrics, @snapshot})

      refute has_element?(view, "#telemetry-collector-error")
      assert has_element?(view, "#telemetry-host")
      assert has_element?(view, "#telemetry-docker-host")
    end
  end

  describe "Telemetry page, Docker storage" do
    # The LiveView runs in its own process, so the client is swapped where it reads it.
    defp docker_df_answers(result) do
      previous = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      on_exit(fn -> Application.put_env(:homelab, :docker_client, previous) end)

      stub(Homelab.Mocks.DockerClient, :get, fn "/system/df", _opts -> result end)
    end

    test "names why the daemon could not be reached", %{conn: conn} do
      docker_df_answers({:error, {:connection_error, %Req.TransportError{reason: :econnrefused}}})

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      render_async(view)

      assert text(view, "#telemetry-docker-storage-error strong") == "Docker daemon unavailable"

      assert text(view, "#telemetry-docker-storage-error code") ==
               "Could not connect to the Docker daemon: connection refused."
    end

    test "tells a daemon that answered with an error from one that is unreachable", %{
      conn: conn
    } do
      docker_df_answers(
        {:error, {:http_error, 500, %{"message" => "a disk usage operation is already running"}}}
      )

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      render_async(view)

      assert text(view, "#telemetry-docker-storage-error strong") ==
               "Could not read Docker disk usage"

      assert text(view, "#telemetry-docker-storage-error code") ==
               "Docker answered HTTP 500: a disk usage operation is already running"
    end
  end

  describe "deployment Traffic tab" do
    @domain "sourceerror.homelab.local"
    @service "sourceerror-homelab-local@docker"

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
      url = "http://localhost:#{bypass.port}/metrics"
      Application.put_env(:homelab, Homelab.System.TraefikMetrics, metrics_url: url)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:homelab, Homelab.System.TraefikMetrics, previous),
          else: Application.delete_env(:homelab, Homelab.System.TraefikMetrics)
      end)

      deployment =
        insert(:deployment,
          tenant: insert(:tenant),
          app_template: insert(:app_template),
          status: :running,
          external_id: "c_sourceerror",
          domain: @domain
        )

      {:ok, bypass: bypass, url: url, deployment: deployment}
    end

    defp traefik_answers(bypass, status, body) do
      Bypass.stub(bypass, "GET", "/metrics", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.resp(status, body)
      end)
    end

    defp scrape_body do
      """
      traefik_service_requests_total{code="200",method="GET",protocol="http",service="#{@service}"} 1200
      """
    end

    # Two samples ten seconds apart, so the window has one interval to draw.
    defp record_history do
      now = DateTime.utc_now()

      for {offset, requests} <- [{-70, 1000}, {-60, 1030}] do
        Telemetry.record_snapshot(
          %{traefik: %{@service => %{requests_total: requests, error_count: 0}}},
          DateTime.add(now, offset, :second)
        )
      end
    end

    defp open_traffic(conn, deployment) do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=traffic")
      view
    end

    test "says Traefik's metrics could not be read, and why, and keeps the history", %{
      conn: conn,
      bypass: bypass,
      url: url,
      deployment: deployment
    } do
      start_supervised!({MetricsCollector, []})
      traefik_answers(bypass, 503, "")
      record_history()

      view = open_traffic(conn, deployment)

      assert has_element?(view, "#traffic-traefik-error", "Could not read Traefik's metrics")
      assert text(view, "#traffic-traefik-error code") == "Traefik answered HTTP 503 at #{url}."

      assert has_element?(view, "#traffic-window-figures")
      refute has_element?(view, "#traffic-response-mix")
      refute has_element?(view, "#traffic-unseen")
      refute has_element?(view, "#traffic-collector-error")
    end

    test "a collector snapshot whose scrape failed says so, and the next one clears it", %{
      conn: conn,
      bypass: bypass,
      deployment: deployment
    } do
      start_supervised!({MetricsCollector, []})
      traefik_answers(bypass, 200, scrape_body())

      view = open_traffic(conn, deployment)
      assert has_element?(view, "#traffic-response-mix")
      refute has_element?(view, "#traffic-traefik-error")

      failed =
        @snapshot
        |> Map.delete(:traefik)
        |> Map.put(
          :traefik_error,
          {:connection_error, %Req.TransportError{reason: :econnrefused}}
        )

      send(view.pid, {:metrics, failed})

      assert text(view, "#traffic-traefik-error code") =~ "connection refused"
      refute has_element?(view, "#traffic-response-mix")

      {:ok, scraped} = TraefikMetrics.collect()
      send(view.pid, {:metrics, Map.put(@snapshot, :traefik, scraped)})

      refute has_element?(view, "#traffic-traefik-error")
      assert has_element?(view, "#traffic-response-mix")
    end

    test "says the metrics collector is not running", %{
      conn: conn,
      bypass: bypass,
      deployment: deployment
    } do
      traefik_answers(bypass, 200, scrape_body())

      view = open_traffic(conn, deployment)

      assert has_element?(
               view,
               "#traffic-collector-error",
               "Could not get a snapshot from the metrics collector"
             )

      assert text(view, "#traffic-collector-error code") ==
               "The metrics collector is not running."

      # Traefik itself answered, so its counters are still drawn.
      assert has_element?(view, "#traffic-response-mix")

      send(view.pid, {:metrics, @snapshot})
      refute has_element?(view, "#traffic-collector-error")
    end

    test "a deployment with no routes reports neither source", %{
      conn: conn,
      bypass: bypass
    } do
      traefik_answers(bypass, 503, "")

      deployment =
        insert(:deployment,
          tenant: insert(:tenant),
          app_template: insert(:app_template),
          status: :running,
          external_id: "c_sourceerror_unrouted",
          domain: nil
        )

      view = open_traffic(conn, deployment)

      assert has_element?(view, "#traffic-unavailable")
      refute has_element?(view, "#traffic-traefik-error")
      refute has_element?(view, "#traffic-collector-error")
    end
  end
end
