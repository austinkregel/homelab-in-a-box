defmodule HomelabWeb.TelemetryActivityRedesignTest do
  @moduledoc """
  The Telemetry and Activity pages as built from the design system: every state each page
  handles, found by element id, with no daisyUI class in any render.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Services.ActivityLog
  alias Homelab.Telemetry
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  @snapshot %{
    cpu_percent: 42.5,
    memory_percent: 60.0,
    memory_used: 8_000_000_000,
    memory_total: 16_000_000_000,
    disk: [%{mount: "/", total: 100, used: 55, percent: 55.0}],
    docker: %{
      "Containers" => 12,
      "ContainersRunning" => 9,
      "ContainersStopped" => 3,
      "Images" => 30,
      "ServerVersion" => "27.0.0"
    },
    traefik: %{
      "app-example-com" => %{
        requests_total: 1234,
        error_count: 7,
        requests_bytes_total: 999,
        responses_bytes_total: 888
      }
    }
  }

  @df %{
    "Volumes" => [
      %{"Name" => "media-data", "UsageData" => %{"Size" => 2_147_483_648, "RefCount" => 1}},
      %{"Name" => "old-cache", "UsageData" => %{"Size" => 5_242_880, "RefCount" => 0}}
    ],
    "Images" => [%{"Size" => 1_073_741_824}],
    "Containers" => [%{"SizeRw" => 1_048_576, "SizeRootFs" => 0}],
    "BuildCache" => [%{"Size" => 2048}]
  }

  defp clean(html) do
    assert DaisyClasses.find(html) == []
    html
  end

  defp render_clean(view), do: view |> render() |> clean()

  defp text(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  # The LiveView runs in its own process, so the client is swapped where it reads it.
  defp use_docker_df(df) do
    previous = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    on_exit(fn -> Application.put_env(:homelab, :docker_client, previous) end)
    test = self()

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/system/df", _opts ->
        send(test, :df_read)
        {:ok, df}

      path, _opts ->
        {:error, {:not_stubbed, path}}
    end)
  end

  describe "Telemetry before the collector reports" do
    test "says it is waiting, with the range control and Docker storage", %{conn: conn} do
      start_supervised!({Homelab.Services.MetricsCollector, []})
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      html = render_clean(view)

      assert has_element?(view, "#telemetry-header h1", "Telemetry")
      assert has_element?(view, "#telemetry-waiting")
      assert text(html, "#telemetry-range") == "Waiting for the first samples"
      assert has_element?(view, "#telemetry-window-30[aria-selected=true]")
      assert has_element?(view, "#telemetry-window-180[aria-selected=false]")
      assert has_element?(view, "#telemetry-window-1440[aria-selected=false]")
      assert has_element?(view, "#telemetry-docker-storage")

      refute has_element?(view, "#telemetry-docker-version")
      refute has_element?(view, "#telemetry-host")
      refute has_element?(view, "#telemetry-docker-host")
      refute has_element?(view, "#telemetry-traffic-section")
    end

    test "reads Docker disk usage after connecting, with Refresh disabled meanwhile", %{
      conn: conn
    } do
      html = conn |> get(~p"/telemetry") |> html_response(200) |> clean()
      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.query(doc, "#telemetry-docker-storage-loading") |> Enum.count() == 1
      assert LazyHTML.query(doc, "#telemetry-volumes-refresh[disabled]") |> Enum.count() == 1
    end

    test "shows an error notice when the Docker daemon can't be reached", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      render_async(view)
      html = render_clean(view)

      assert has_element?(view, "#telemetry-docker-storage-error[role=alert]")
      assert text(html, "#telemetry-docker-storage-error strong") == "Docker daemon unavailable"
      assert has_element?(view, "#telemetry-volumes-refresh:not([disabled])")
      refute has_element?(view, "#telemetry-volumes")
      refute has_element?(view, "#telemetry-volumes-summary")
    end
  end

  describe "Telemetry Docker storage and volumes" do
    test "lists sizes from the daemon and marks unused volumes", %{conn: conn} do
      use_docker_df(@df)

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      render_async(view)
      html = render_clean(view)

      assert text(html, "#telemetry-storage-volumes .hl-kv-value") == "2.0 GB"
      assert text(html, "#telemetry-storage-images .hl-kv-value") == "1.0 GB"
      assert text(html, "#telemetry-storage-containers .hl-kv-value") == "1.0 MB"
      assert text(html, "#telemetry-storage-build-cache .hl-kv-value") == "2.0 KB"

      assert text(html, "#telemetry-volumes-summary") ==
               "2 volumes · 1 in use · 5.0 MB reclaimable"

      assert has_element?(view, "#telemetry-volume-media-data .hl-mono", "media-data")
      refute has_element?(view, "#telemetry-volume-media-data .hl-state")
      assert has_element?(view, "#telemetry-volume-old-cache .hl-state.hl-ink-subtle", "Unused")
      assert text(html, "#telemetry-volume-old-cache td.hl-num") == "5.0 MB"
    end

    test "says when the daemon has no volumes", %{conn: conn} do
      use_docker_df(Map.put(@df, "Volumes", []))

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      render_async(view)
      render_clean(view)

      assert has_element?(view, "#telemetry-volumes-empty")
      refute has_element?(view, "#telemetry-volumes")
    end

    test "Refresh reads the daemon again", %{conn: conn} do
      use_docker_df(@df)

      {:ok, view, _html} = live(conn, ~p"/telemetry")
      assert_receive :df_read

      render_async(view)
      view |> element("#telemetry-volumes-refresh") |> render_click() |> clean()
      assert_receive :df_read

      render_async(view)
      render_clean(view)
      assert has_element?(view, "#telemetry-volumes")
    end
  end

  describe "Telemetry with samples" do
    setup do
      now = DateTime.utc_now()
      first = DateTime.add(now, -20 * 60, :second)
      last = DateTime.add(now, -60, :second)
      Telemetry.record_snapshot(%{@snapshot | cpu_percent: 12.0}, first)
      Telemetry.record_snapshot(@snapshot, last)
      {:ok, first: first, last: last}
    end

    test "writes out the exact range the charts cover", %{conn: conn, first: first, last: last} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      send(view.pid, {:metrics, @snapshot})
      html = render_clean(view)

      expected =
        "#{Calendar.strftime(first, "%b %-d, %H:%M")} – " <>
          "#{Calendar.strftime(last, "%b %-d, %H:%M")} UTC"

      assert text(html, "#telemetry-range") == expected
    end

    test "puts the Docker version and running count in the header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      send(view.pid, {:metrics, @snapshot})
      html = render_clean(view)

      assert text(html, "#telemetry-docker-version") == "Docker 27.0.0"
      assert text(html, "#telemetry-containers") == "9 of 12 containers running"
    end

    test "draws CPU in the primary text colour and Memory and disks in info", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      send(view.pid, {:metrics, @snapshot})
      html = render_clean(view)

      assert text(html, "#telemetry-cpu .hl-metric-value") == "42.5%"

      assert html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#telemetry-cpu .hl-figures span")
             |> Enum.map(&LazyHTML.text/1) == ["Max42.5%", "Min12.0%"]

      assert text(html, "#telemetry-memory .hl-metric-value") == "60.0%"
      assert text(html, "#telemetry-disk-0 h3") == "/"
      assert text(html, "#telemetry-disk-0 .hl-metric-value") == "55.0%"

      doc = LazyHTML.from_fragment(html)
      bars = fn id -> LazyHTML.query(doc, "##{id} .opacity-55") end

      cpu_bars = bars.("telemetry-cpu-chart")
      assert Enum.count(cpu_bars) == 2

      assert cpu_bars
             |> LazyHTML.attribute("class")
             |> Enum.all?(&(&1 =~ "bg-[var(--primary-text)]"))

      assert cpu_bars
             |> LazyHTML.attribute("class")
             |> Enum.all?(&(&1 =~ "group-hover:opacity-100"))

      for id <- ["telemetry-memory-chart", "telemetry-disk-0-chart"] do
        chart_bars = bars.(id)
        assert Enum.count(chart_bars) == 2
        assert chart_bars |> LazyHTML.attribute("class") |> Enum.all?(&(&1 =~ "bg-[var(--info)]"))
      end

      assert has_element?(view, "#telemetry-cpu-chart svg[aria-label^='CPU, ']")
      assert has_element?(view, "#telemetry-cpu-chart .hl-tip-row", "42.5%")
    end

    test "keeps the running-containers trend and lists proxy traffic per service", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      send(view.pid, {:metrics, @snapshot})
      html = render_clean(view)

      assert text(html, "#telemetry-docker-running .hl-kv-value") == "9"
      assert text(html, "#telemetry-docker-total .hl-kv-value") == "12"
      assert text(html, "#telemetry-docker-stopped .hl-kv-value") == "3"
      assert text(html, "#telemetry-docker-images .hl-kv-value") == "30"
      assert has_element?(view, "#telemetry-docker-running-trend svg")

      assert text(html, "#telemetry-traffic-count") == "1 service"
      row = "[id='telemetry-traffic-app-example-com']"
      assert has_element?(view, "#{row} td.hl-mono", "app-example-com")
      assert has_element?(view, "#{row} svg.text-info")
      assert text(html, "#{row} td.hl-num") == "1.2K 7"
    end

    test "switching the window selects it and keeps the charts", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      send(view.pid, {:metrics, @snapshot})

      view |> element("#telemetry-window-1440") |> render_click() |> clean()

      assert has_element?(view, "#telemetry-window-1440[aria-selected=true]")
      assert has_element?(view, "#telemetry-window-30[aria-selected=false]")
      assert has_element?(view, "#telemetry-cpu-chart svg")
    end
  end

  describe "Telemetry with a snapshot but nothing recorded" do
    test "says each chart has no samples and that no traffic is known", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/telemetry")
      send(view.pid, {:metrics, Map.delete(@snapshot, :traefik)})
      html = render_clean(view)

      assert has_element?(view, "p#telemetry-cpu-chart", "No samples in this window")
      assert has_element?(view, "p#telemetry-memory-chart", "No samples in this window")
      assert text(html, "#telemetry-cpu .hl-metric-value") == "—"
      assert text(html, "#telemetry-range") == "Waiting for the first samples"
      refute has_element?(view, "#telemetry-disks")
      refute has_element?(view, "#telemetry-docker-running-trend")
      assert has_element?(view, "#telemetry-traffic-empty")
    end
  end

  describe "Activity" do
    setup do
      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, []} end)
      |> stub(:driver_id, fn -> "docker" end)
      |> stub(:display_name, fn -> "Docker" end)

      Homelab.Mocks.Gateway
      |> stub(:driver_id, fn -> "traefik" end)
      |> stub(:display_name, fn -> "Traefik" end)

      :ok
    end

    test "says there is no activity yet", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/activity")
      html = render_clean(view)

      assert has_element?(view, "#activity-header h1", "Activity Log")
      assert text(html, "#activity-count") == "0 events"
      assert has_element?(view, "#activity-empty")
      refute has_element?(view, "#activity-list")
      refute has_element?(view, "#activity-warnings")
      refute has_element?(view, "#activity-errors")
    end

    test "lists each event with its level, what happened, the app and when", %{conn: conn} do
      deployment =
        insert(:deployment,
          app_template: insert(:app_template, name: "Sonarr", slug: "sonarr"),
          external_id: "sonarr1"
        )

      ActivityLog.info("deploy", "Sonarr deployed", %{deployment_id: deployment.id})
      ActivityLog.warn("reconciler", "Sonarr restarted", %{deployment_id: deployment.id})
      ActivityLog.error("backup", "Backup failed", %{deployment_id: deployment.id})

      ids =
        Homelab.Audit.list_recent(10)
        |> Map.new(fn entry -> {entry.metadata["message"], "#activity-#{entry.id}"} end)

      {:ok, view, _html} = live(conn, ~p"/activity")
      html = render_clean(view)

      assert text(html, "#activity-count") == "3 events"
      assert has_element?(view, "#activity-warnings.hl-ink-warning", "1 warning")
      assert has_element?(view, "#activity-errors.hl-ink-error", "1 error")

      info = ids["Sonarr deployed"]
      assert has_element?(view, "#{info} .hl-item-status.hl-ink-info[aria-label=Info]")
      assert has_element?(view, "#{info} .hl-item-title", "Sonarr deployed")
      assert text(html, "#{info} .hl-item-sub") == "Deploy · Sonarr"
      assert text(html, "#{info} .hl-item-meta") == "just now"

      warn = ids["Sonarr restarted"]
      assert has_element?(view, "#{warn} .hl-item-status.hl-ink-warning[aria-label=Warning]")
      assert text(html, "#{warn} .hl-item-sub") == "Reconciler · Sonarr"

      error = ids["Backup failed"]
      assert has_element?(view, "#{error} .hl-item-status.hl-ink-error[aria-label=Error]")
      assert text(html, "#{error} .hl-item-sub") == "Backup · Sonarr"
    end

    test "names the user who did it and counts errors in the plural", %{conn: conn, user: user} do
      Homelab.Audit.log("deployment.error", "deployment", 1, user_id: user.id)
      Homelab.Audit.log("deployment.error", "deployment", 2, user_id: user.id)

      {:ok, view, _html} = live(conn, ~p"/activity")
      html = render_clean(view)

      assert has_element?(view, "#activity-errors", "2 errors")
      assert text(html, "#activity-list .hl-item-sub") =~ "Deployment · #1 · #{user.email}"
    end
  end
end
