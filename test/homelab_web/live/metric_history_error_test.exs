defmodule HomelabWeb.MetricHistoryErrorTest do
  @moduledoc """
  When the metric history cannot be read, the Telemetry page and a deployment's Traffic
  tab say so and why, instead of drawing the empty charts of a window with no samples.

  The failure is real: the test renames the `metric_samples` table inside its sandbox
  transaction (Postgres DDL is transactional, so the rename is rolled back with the test),
  and every history query then fails in Postgres with `undefined_table`.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Repo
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
    traefik: %{"app-example-com" => %{requests_total: 1234, error_count: 7}}
  }

  defp break_metric_history do
    Repo.query!("ALTER TABLE metric_samples RENAME TO metric_samples_unreadable")
    :ok
  end

  describe "Telemetry page" do
    test "says the history could not be read, and why, instead of empty charts", %{conn: conn} do
      Telemetry.record_snapshot(@snapshot)
      break_metric_history()

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      send(view.pid, {:metrics, @snapshot})
      _ = render(view)

      refute has_element?(view, "#telemetry-cpu-chart", "No samples in this window")
      refute has_element?(view, "#telemetry-memory-chart")
      refute has_element?(view, "#telemetry-traffic-empty")
      refute has_element?(view, "#telemetry-range", "Waiting for the first samples")

      assert has_element?(view, "#telemetry-series-error", "Could not read the metric history")
      assert has_element?(view, "#telemetry-series-error", "metric_samples")
      assert has_element?(view, "#telemetry-series-error", "undefined_table")
    end

    test "shows the error before the collector's first snapshot too", %{conn: conn} do
      break_metric_history()

      {:ok, view, _html} = live(conn, ~p"/telemetry")

      assert has_element?(view, "#telemetry-series-error", "undefined_table")
      refute has_element?(view, "#telemetry-waiting")
    end

    test "draws the charts again once the history reads", %{conn: conn} do
      Telemetry.record_snapshot(@snapshot)
      break_metric_history()

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      send(view.pid, {:metrics, @snapshot})
      assert has_element?(view, "#telemetry-series-error")

      Repo.query!("ALTER TABLE metric_samples_unreadable RENAME TO metric_samples")
      send(view.pid, {:metrics, @snapshot})
      _ = render(view)

      refute has_element?(view, "#telemetry-series-error")
      assert has_element?(view, "#telemetry-cpu-chart svg")
      assert has_element?(view, "#telemetry-traffic-app-example-com")
    end
  end

  describe "deployment Traffic tab" do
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
          external_id: "c_historyerror",
          domain: "historyerror.homelab.local"
        )

      {:ok, deployment: deployment}
    end

    test "says the traffic history could not be read, and why", %{
      conn: conn,
      deployment: deployment
    } do
      break_metric_history()

      {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=traffic")

      refute has_element?(view, "#traffic-requests-chart", "No samples in this window")
      refute has_element?(view, "#traffic-window-figures")
      refute has_element?(view, "#traffic-unseen")
      refute has_element?(view, "#traffic-unavailable")

      assert has_element?(view, "#traffic-error", "Could not read the traffic history")
      assert has_element?(view, "#traffic-error", "metric_samples")
      assert has_element?(view, "#traffic-error", "undefined_table")
    end

    test "changing the window while the history is unreadable keeps saying so", %{
      conn: conn,
      deployment: deployment
    } do
      break_metric_history()

      {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=traffic")
      render_click(view, "set_traffic_window", %{"minutes" => "1440"})

      assert has_element?(view, "#traffic-error", "undefined_table")
      refute has_element?(view, "#traffic-window-figures")
    end
  end
end
