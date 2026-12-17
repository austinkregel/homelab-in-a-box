defmodule HomelabWeb.MetricFailureVisibilityTest do
  @moduledoc """
  The Dashboard, the Telemetry page and a deployment's Traffic tab say when a metrics
  source failed, and why, instead of showing what they show for a source with nothing to
  report: a collector that cannot answer, a Traefik scrape that failed, a snapshot that
  could not be saved to the metric history, a prune that failed, a history that cannot
  be read, and a Docker disk usage read that is slow or crashes.

  The test environment does not start the metrics collector, so a page opened without
  `start_supervised!(MetricsCollector)` meets a collector that is not running. History
  reads fail for real: the test renames the `metric_samples` table inside its sandbox
  transaction, which is rolled back with the test.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Repo
  alias Homelab.Services.MetricsCollector
  alias Homelab.System.TraefikMetrics
  alias Homelab.Telemetry

  setup :set_mox_global
  setup :verify_on_exit!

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

    :ok
  end

  @snapshot %{
    cpu_percent: 42.5,
    memory_percent: 60.0,
    memory_used: 8_000_000_000,
    memory_total: 16_000_000_000,
    disk: [%{mount: "/", total: 100, used: 55, percent: 55.0}],
    docker: %{"Containers" => 12, "ContainersRunning" => 9, "ServerVersion" => "27.0.0"},
    traefik: %{
      "app-example-com" => %{
        requests_total: 1234,
        error_count: 7,
        requests_bytes_total: 999,
        responses_bytes_total: 888
      }
    }
  }

  @scrape_failure {:connection_error, %Req.TransportError{reason: :econnrefused}}

  @history_error "Postgrex.Error: ERROR 42P01 (undefined_table) relation \"metric_samples\" does not exist"

  @df %{
    "Volumes" => [
      %{"Name" => "media-data", "UsageData" => %{"Size" => 2_147_483_648, "RefCount" => 1}}
    ],
    "Images" => [],
    "Containers" => [],
    "BuildCache" => []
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

  defp broadcast(view, snapshot) do
    send(view.pid, {:metrics, snapshot})
    _ = :sys.get_state(view.pid)
    view
  end

  defp failed_scrape(snapshot) do
    snapshot
    |> Map.delete(:traefik)
    |> Map.put(:traefik_error, @scrape_failure)
  end

  defp break_metric_history,
    do: Repo.query!("ALTER TABLE metric_samples RENAME TO metric_samples_unreadable")

  defp mend_metric_history,
    do: Repo.query!("ALTER TABLE metric_samples_unreadable RENAME TO metric_samples")

  # The LiveView and its tasks run in their own processes, so the client is swapped
  # where they read it.
  defp docker_df(fun) do
    previous = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    on_exit(fn -> Application.put_env(:homelab, :docker_client, previous) end)

    stub(Homelab.Mocks.DockerClient, :get, fn "/system/df", _opts -> fun.() end)
  end

  describe "Dashboard, metrics collector" do
    test "says the collector is not running, and a snapshot replaces the error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(
               view,
               "#dashboard-collector-error",
               "Could not get a snapshot from the metrics collector"
             )

      assert text(view, "#dashboard-collector-error code") ==
               "The metrics collector is not running."

      broadcast(view, @snapshot)

      refute has_element?(view, "#dashboard-collector-error")
      assert has_element?(view, "#dashboard-host")
    end

    test "says nothing is wrong while a running collector has no snapshot yet", %{conn: conn} do
      start_supervised!({MetricsCollector, []})

      {:ok, view, _html} = live(conn, ~p"/")

      refute has_element?(view, "#dashboard-collector-error")
      refute has_element?(view, "#dashboard-host")
    end
  end

  describe "Dashboard, Traefik scrape" do
    test "says why Traefik could not be read instead of hiding the traffic section", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      broadcast(view, failed_scrape(@snapshot))

      assert has_element?(view, "#dashboard-traffic-error", "Could not read Traefik's metrics")

      assert text(view, "#dashboard-traffic-error code") ==
               TraefikMetrics.error_message(@scrape_failure)

      refute has_element?(view, "#dashboard-traffic-rows")

      broadcast(view, @snapshot)

      refute has_element?(view, "#dashboard-traffic-error")
      assert has_element?(view, "#dashboard-traffic-rows")
    end
  end

  describe "Dashboard, metric history" do
    test "says a snapshot could not be saved to the history", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      broadcast(view, Map.put(@snapshot, :history_error, @history_error))

      assert has_element?(
               view,
               "#dashboard-history-error",
               "Could not save the latest snapshot to the metric history"
             )

      assert text(view, "#dashboard-history-error code") == @history_error

      broadcast(view, @snapshot)
      refute has_element?(view, "#dashboard-history-error")
    end

    test "says the history could not be read instead of drawing empty charts", %{conn: conn} do
      Telemetry.record_snapshot(@snapshot)
      break_metric_history()

      {:ok, view, _html} = live(conn, ~p"/")
      broadcast(view, @snapshot)

      assert has_element?(view, "#dashboard-series-error", "Could not read the metric history")
      assert has_element?(view, "#dashboard-series-error", "undefined_table")
      refute has_element?(view, "#dashboard-host")

      mend_metric_history()
      broadcast(view, @snapshot)

      refute has_element?(view, "#dashboard-series-error")
      assert has_element?(view, "#dashboard-cpu")
      assert has_element?(view, "#dashboard-disk", "Disk /")
    end
  end

  describe "Telemetry page, Traefik scrape" do
    test "says why Traefik could not be read instead of \"No traffic metrics yet\"", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      broadcast(view, failed_scrape(@snapshot))

      assert has_element?(view, "#telemetry-traffic-error", "Could not read Traefik's metrics")

      assert text(view, "#telemetry-traffic-error code") ==
               TraefikMetrics.error_message(@scrape_failure)

      refute has_element?(view, "#telemetry-traffic-empty")
    end

    test "still lists the traffic recorded before the scrape failed", %{conn: conn} do
      Telemetry.record_snapshot(@snapshot)

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      broadcast(view, failed_scrape(@snapshot))

      assert has_element?(view, "#telemetry-traffic-error")
      assert has_element?(view, "#telemetry-traffic-app-example-com")
    end
  end

  describe "Telemetry page, metric history" do
    test "says a snapshot could not be saved to the history", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      broadcast(view, Map.put(@snapshot, :history_error, @history_error))

      assert has_element?(
               view,
               "#telemetry-history-error",
               "Could not save the latest snapshot to the metric history"
             )

      assert text(view, "#telemetry-history-error code") == @history_error

      broadcast(view, @snapshot)
      refute has_element?(view, "#telemetry-history-error")
    end

    test "says old samples could not be deleted", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      broadcast(view, Map.put(@snapshot, :prune_error, @history_error))

      assert has_element?(
               view,
               "#telemetry-prune-error",
               "Could not delete metric samples older than #{Telemetry.retention_days()} days"
             )

      assert text(view, "#telemetry-prune-error code") == @history_error

      broadcast(view, @snapshot)
      refute has_element?(view, "#telemetry-prune-error")
    end
  end

  describe "Telemetry page, Docker disk usage" do
    test "the page answers while the daemon is still reading", %{conn: conn} do
      test = self()

      docker_df(fn ->
        send(test, {:df_reading, self()})

        receive do
          :answer -> {:ok, @df}
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      assert_receive {:df_reading, reader}, 2_000

      # An event sent while the daemon is still reading is handled now, not after it.
      click =
        Task.async(fn -> view |> element("#telemetry-window-180") |> render_click() end)

      assert {:ok, _html} = Task.yield(click, 2_000)

      assert has_element?(view, "#telemetry-window-180[aria-selected=true]")
      assert has_element?(view, "#telemetry-docker-storage-loading")
      assert has_element?(view, "#telemetry-volumes-refresh[disabled]")

      send(reader, :answer)
      render_async(view)

      refute has_element?(view, "#telemetry-docker-storage-loading")
      assert has_element?(view, "#telemetry-volume-media-data")
    end

    test "a read that crashes is shown as failed, with why", %{conn: conn} do
      docker_df(fn -> raise "the df socket closed" end)

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      render_async(view)

      assert has_element?(
               view,
               "#telemetry-docker-storage-error",
               "Could not read Docker disk usage"
             )

      assert has_element?(view, "#telemetry-docker-storage-error code", "the df socket closed")
      refute has_element?(view, "#telemetry-docker-storage-loading")
      assert has_element?(view, "#telemetry-volumes-refresh:not([disabled])")
    end
  end

  describe "deployment Traffic tab, metric history" do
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

      deployment =
        insert(:deployment,
          tenant: insert(:tenant),
          app_template: insert(:app_template),
          status: :running,
          external_id: "c_history_error",
          domain: "historyerror.homelab.local"
        )

      {:ok, deployment: deployment}
    end

    test "says a snapshot could not be saved to the history", %{
      conn: conn,
      deployment: deployment
    } do
      start_supervised!({MetricsCollector, []})
      {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=traffic")
      refute has_element?(view, "#traffic-history-error")

      broadcast(view, Map.put(@snapshot, :history_error, @history_error))

      assert has_element?(
               view,
               "#traffic-history-error",
               "Could not save the latest snapshot to the metric history"
             )

      assert text(view, "#traffic-history-error code") == @history_error

      broadcast(view, @snapshot)
      refute has_element?(view, "#traffic-history-error")
    end
  end
end
