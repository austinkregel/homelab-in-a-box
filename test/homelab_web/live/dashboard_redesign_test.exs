defmodule HomelabWeb.DashboardRedesignTest do
  @moduledoc """
  The Dashboard as built from the design system: every state the page handles, found by
  element id, with no daisyUI class in any render.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Telemetry
  alias HomelabWeb.DaisyClasses
  alias HomelabWeb.DashboardLive

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    # The activity log is one ring buffer for the whole VM, so other tests' events are in
    # it unless it is emptied first.
    Agent.update(Homelab.Services.ActivityLog, fn _events -> [] end)

    :ok
  end

  @metrics %{
    cpu_percent: 23.4,
    memory_percent: 30.0,
    memory_used: 10_093_173_145,
    memory_total: 33_607_000_000,
    disk: [
      %{mount: "/", total: 773_094_113_280, used: 550_443_008_000, percent: 71.2},
      %{mount: "/media", total: 100, used: 10, percent: 10.0}
    ],
    docker: %{"Containers" => 34, "ContainersRunning" => 27}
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

  defp texts(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&String.trim(LazyHTML.text(&1)))
  end

  # The head figures of a metric card, as {label, value}.
  defp figures(html, card) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{card} .hl-figures > span")
    |> Enum.map(fn span ->
      value = span |> LazyHTML.query("b") |> LazyHTML.text()
      {String.trim_trailing(LazyHTML.text(span), value), value}
    end)
  end

  defp attribute(html, selector, name) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
  end

  defp send_metrics(view, metrics) do
    send(view.pid, {:metrics, metrics})
    _ = :sys.get_state(view.pid)
    render_clean(view)
  end

  defp app(tenant, name, status, opts \\ []) do
    template =
      insert(:app_template, name: name, exposure_mode: Keyword.get(opts, :exposure, :public))

    insert(:deployment,
      tenant: tenant,
      app_template: template,
      status: status,
      domain: Keyword.get(opts, :domain),
      error_message: Keyword.get(opts, :error)
    )
  end

  describe "with nothing deployed and no host metrics" do
    test "shows the header, empty lists and no host, attention or traffic section", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      html = render_clean(view)

      assert has_element?(view, "#dashboard-header h1", "Dashboard")
      assert text(html, "#dashboard-count") == "0 apps in 0 spaces"
      refute has_element?(view, "[id^=dashboard-count-]")

      assert has_element?(view, "a#dashboard-telemetry.hl-btn-secondary[href='/telemetry']")

      assert has_element?(
               view,
               "a#dashboard-deploy.hl-btn-primary.hl-btn-lifted[href='/deploy/new']",
               "Deploy app"
             )

      refute has_element?(view, "#dashboard-attention")
      refute has_element?(view, "#dashboard-host")
      refute has_element?(view, "#dashboard-traffic")

      assert has_element?(view, "#dashboard-deployments-empty", "No deployments yet")
      assert has_element?(view, "#dashboard-browse-catalog[href='/catalog']")
      refute has_element?(view, "#dashboard-all-apps")

      assert has_element?(view, "#dashboard-spaces-empty", "No spaces yet")
      assert has_element?(view, "#dashboard-first-space[phx-click=open_create_space]")

      assert has_element?(view, "#dashboard-activity-empty", "No activity yet")
      assert has_element?(view, "#dashboard-activity-live.hl-ink-success", "Live")
    end
  end

  describe "header" do
    test "counts apps and spaces and states each status present, in order", %{conn: conn} do
      media = insert(:tenant, name: "Media")
      insert(:tenant, name: "Games")
      app(media, "plex", :running)
      app(media, "sonarr", :running)
      app(media, "qbittorrent", :failed)
      app(media, "lidarr", :pending)
      app(media, "vscode", :stopped)

      {:ok, view, _html} = live(conn, ~p"/")
      html = render_clean(view)

      assert text(html, "#dashboard-count") == "5 apps in 2 spaces"
      assert has_element?(view, "#dashboard-count-running.hl-state.hl-ink-success", "2 running")
      assert has_element?(view, "#dashboard-count-failed.hl-ink-error", "1 failed")
      assert has_element?(view, "#dashboard-count-pending.hl-ink-warning", "1 pending")
      assert has_element?(view, "#dashboard-count-stopped.hl-ink-subtle", "1 stopped")
      refute has_element?(view, "#dashboard-count-deploying")

      ids = attribute(html, ".hl-header-facts .hl-state", "id")

      assert ids == [
               "dashboard-count-running",
               "dashboard-count-failed",
               "dashboard-count-pending",
               "dashboard-count-stopped"
             ]
    end
  end

  describe "needs attention" do
    test "lists each failed deployment with its reason and space, linking to it", %{
      conn: conn
    } do
      media = insert(:tenant, name: "Media")
      failed = app(media, "qbittorrent", :failed, error: "Container exited with code 1")
      app(media, "plex", :running)

      {:ok, view, _html} = live(conn, ~p"/")
      html = render_clean(view)

      row = "#dashboard-attention-#{failed.id}"
      assert has_element?(view, "#dashboard-attention-heading h2", "Needs attention")
      assert text(html, "#dashboard-attention-count") == "1 app"
      assert has_element?(view, "a#{row}.hl-item[href='/deployments/#{failed.id}']")
      assert has_element?(view, "#{row} .hl-item-status.hl-ink-error[aria-label=Failed]")
      assert text(html, "#{row} .hl-item-title") == "qbittorrent"
      assert text(html, "#{row}-reason") == "Container exited with code 1"
      assert text(html, "#{row} .hl-item-meta") == "Media"

      assert Enum.count(
               LazyHTML.query(LazyHTML.from_fragment(html), "#dashboard-attention-list > a")
             ) == 1
    end

    test "a failed deployment with no message has no reason line", %{conn: conn} do
      failed = app(insert(:tenant), "qbittorrent", :failed)

      {:ok, view, _html} = live(conn, ~p"/")
      render_clean(view)

      assert has_element?(view, "#dashboard-attention-#{failed.id}")
      refute has_element?(view, "#dashboard-attention-#{failed.id}-reason")
      refute has_element?(view, "#dashboard-attention-#{failed.id} .hl-item-sub")
    end

    test "is absent when nothing has failed", %{conn: conn} do
      app(insert(:tenant), "plex", :running)

      {:ok, view, _html} = live(conn, ~p"/")
      render_clean(view)

      refute has_element?(view, "#dashboard-attention")
    end
  end

  describe "host" do
    test "shows CPU, Memory and Disk cards with the window's max and min", %{conn: conn} do
      now = DateTime.utc_now()

      for {cpu, minutes_ago} <- [{41.0, 20}, {11.0, 10}, {20.0, 5}] do
        Telemetry.record_snapshot(
          %{@metrics | cpu_percent: cpu},
          DateTime.add(now, -minutes_ago * 60, :second)
        )
      end

      {:ok, view, _html} = live(conn, ~p"/")
      html = send_metrics(view, @metrics)

      assert has_element?(view, "#dashboard-host-heading h2", "Host")
      assert text(html, "#dashboard-host-heading .hl-subtle") == "Last 30 minutes"

      assert text(html, "#dashboard-cpu h3") == "CPU"
      assert text(html, "#dashboard-cpu .hl-metric-value") == "23.4%"
      assert figures(html, "#dashboard-cpu") == [{"Max", "41.0%"}, {"Min", "11.0%"}]
      assert text(html, "#dashboard-cpu-foot") == "27 of 34 containers running"

      assert attribute(html, "#dashboard-cpu-chart path", "style") == [
               "stroke: var(--primary-text)"
             ]

      assert List.last(attribute(html, "#dashboard-cpu-chart text", "text-anchor")) == "end"
      assert texts(html, "#dashboard-cpu-chart text") == ["0%", "25%", "50%"]

      assert text(html, "#dashboard-memory .hl-metric-value") == "30.0%"
      assert text(html, "#dashboard-memory-foot") == "9.4 GB of 31.3 GB in use"
      assert attribute(html, "#dashboard-memory-chart path", "style") == ["stroke: var(--info)"]
      assert texts(html, "#dashboard-memory-chart text") == ["0%", "50%", "100%"]

      assert text(html, "#dashboard-disk h3") == "Disk /"
      assert text(html, "#dashboard-disk .hl-metric-value") == "71.2%"
      assert text(html, "#dashboard-disk-foot") == "512.6 GB of 720.0 GB in use"
      assert attribute(html, "#dashboard-disk-chart path", "style") == ["stroke: var(--info)"]
    end

    test "leaves out samples older than the window when seeding", %{conn: conn} do
      now = DateTime.utc_now()
      Telemetry.record_snapshot(%{@metrics | cpu_percent: 99.0}, DateTime.add(now, -31 * 60))
      Telemetry.record_snapshot(%{@metrics | cpu_percent: 12.0}, DateTime.add(now, -10 * 60))

      {:ok, view, _html} = live(conn, ~p"/")
      html = send_metrics(view, @metrics)

      assert figures(html, "#dashboard-cpu") == [{"Max", "12.0%"}, {"Min", "12.0%"}]
    end

    test "a series with one sample is drawn as a point", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      html = send_metrics(view, Map.delete(@metrics, :disk))

      assert has_element?(view, "#dashboard-cpu-chart circle")
      refute has_element?(view, "#dashboard-cpu-chart path")
      assert figures(html, "#dashboard-cpu") == [{"Max", "23.4%"}, {"Min", "23.4%"}]
    end

    test "says there is no disk data when the snapshot has no disks", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      html = send_metrics(view, Map.delete(@metrics, :disk))

      assert text(html, "#dashboard-disk h3") == "Disk"
      assert has_element?(view, "#dashboard-disk-none", "No disk data")
    end

    test "leaves out a foot line the snapshot has no figures for", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      send_metrics(view, %{cpu_percent: 5.0, memory_percent: 10.0})

      refute has_element?(view, "#dashboard-cpu-foot")
      refute has_element?(view, "#dashboard-memory-foot")
    end

    test "trim_to_window drops points recorded more than 30 minutes before now" do
      now = ~U[2026-12-17 12:00:00Z]

      series = [
        %{value: 1.0, recorded_at: ~U[2026-12-17 11:29:59Z]},
        %{value: 2.0, recorded_at: ~U[2026-12-17 11:30:00Z]},
        %{value: 3.0, recorded_at: ~U[2026-12-17 11:59:00Z]}
      ]

      assert DashboardLive.trim_to_window(series, now) == Enum.drop(series, 1)
    end
  end

  describe "recent deployments and spaces" do
    test "lists deployments with their status, how they are reached and their space", %{
      conn: conn
    } do
      media = insert(:tenant, name: "Media")
      plex = app(media, "plex", :running, domain: "plex.example.dev")
      internal = app(media, "db", :pending, exposure: :service)
      host = app(media, "vscode", :stopped, exposure: :host)

      {:ok, view, _html} = live(conn, ~p"/")
      html = render_clean(view)

      assert has_element?(view, "a#dashboard-all-apps[href='/apps']", "All 3 apps")

      row = "#dashboard-deployment-#{plex.id}"

      assert has_element?(
               view,
               "#{row}[phx-click=navigate_deployment][phx-value-id='#{plex.id}']"
             )

      assert has_element?(view, "#{row} .hl-item-status.hl-ink-success[aria-label=Running]")
      assert text(html, "#{row}-domain") == "plex.example.dev"
      assert has_element?(view, "#{row}-domain.hl-mono")
      assert text(html, "#{row} .hl-item-meta") == "Media"

      assert has_element?(
               view,
               "#dashboard-deployment-#{internal.id} .hl-ink-warning[aria-label=Pending]"
             )

      assert text(html, "#dashboard-deployment-#{internal.id}-reach") == "Internal only"

      assert has_element?(
               view,
               "#dashboard-deployment-#{host.id} .hl-ink-faint[aria-label=Stopped]"
             )

      assert text(html, "#dashboard-deployment-#{host.id}-reach") == "Host ports"

      view |> element(row) |> render_click()
      assert_redirect(view, ~p"/deployments/#{plex.id}")
    end

    test "shows the ten deployments that most need attention", %{conn: conn} do
      tenant = insert(:tenant)
      for n <- 1..11, do: app(tenant, "app #{n}", :running)

      {:ok, view, _html} = live(conn, ~p"/")
      html = render_clean(view)

      rows =
        LazyHTML.query(LazyHTML.from_fragment(html), "#dashboard-deployments-list > .hl-item")

      assert Enum.count(rows) == 10
      assert has_element?(view, "#dashboard-all-apps", "All 11 apps")
    end

    test "lists spaces with their app counts; only a space that is not active has a pill", %{
      conn: conn
    } do
      media = insert(:tenant, name: "Media", slug: "media")
      dev = insert(:tenant, name: "Development", status: :suspended)
      old = insert(:tenant, name: "Old", status: :archived)
      app(media, "plex", :running)
      app(media, "sonarr", :running)
      app(dev, "vscode", :stopped)

      {:ok, view, _html} = live(conn, ~p"/")
      html = render_clean(view)

      assert has_element?(
               view,
               "a#dashboard-space-#{media.id}.hl-item[href='/spaces/#{media.id}']"
             )

      assert text(html, "#dashboard-space-#{media.id} .hl-item-sub") == "2 apps · media"
      refute has_element?(view, "#dashboard-space-#{media.id} .hl-pill")

      assert text(html, "#dashboard-space-#{dev.id} .hl-item-sub") =~ "1 app ·"

      assert has_element?(
               view,
               "#dashboard-space-#{dev.id}-status.hl-pill.hl-warning",
               "Suspended"
             )

      assert text(html, "#dashboard-space-#{old.id} .hl-item-sub") =~ "0 apps ·"
      assert has_element?(view, "#dashboard-space-#{old.id}-status.hl-pill", "Archived")
      refute has_element?(view, "#dashboard-space-#{old.id}-status.hl-warning")
    end

    test "New opens the create-space dialog", %{conn: conn} do
      insert(:tenant)
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("#dashboard-new-space") |> render_click()
      render_clean(view)

      assert has_element?(view, "#create-space-modal.hl-overlay [role=dialog]")

      assert has_element?(
               view,
               "#create-space-form[phx-submit=save_space][phx-change=validate_space]"
             )

      assert has_element?(
               view,
               "#create-space-form input[name='tenant[name]'][phx-blur=generate_slug]"
             )

      assert has_element?(view, "#create-space-submit.hl-btn-primary[form=create-space-form]")

      view |> element("#create-space-cancel") |> render_click()
      refute has_element?(view, "#create-space-modal")
    end
  end

  describe "traffic" do
    @traefik %{
      "plex-example-dev@docker" => %{
        requests_total: 31_700,
        requests_bytes_total: 197_342_003,
        responses_bytes_total: 12_240_656_000,
        error_count: 2
      },
      "git-example-dev@docker" => %{
        requests_total: 22_100,
        requests_bytes_total: 432_643_000,
        responses_bytes_total: 3_435_973_836,
        error_count: 0
      },
      "homelab@file" => %{
        requests_total: 1_000,
        requests_bytes_total: 0,
        responses_bytes_total: 0,
        error_count: 0
      }
    }

    test "shows each app's lifetime counters and the total for every service", %{conn: conn} do
      tenant = insert(:tenant)
      plex = app(tenant, "plex", :running, domain: "plex.example.dev")
      gitea = app(tenant, "gitea", :running, domain: "git.example.dev")

      {:ok, view, _html} = live(conn, ~p"/")
      html = send_metrics(view, Map.put(@metrics, :traefik, @traefik))

      assert has_element?(view, "#dashboard-traffic-heading h2", "Traffic")
      assert text(html, "#dashboard-traffic-heading .hl-subtle") == "Since Traefik last restarted"
      assert has_element?(view, "#dashboard-traffic .hl-table-well table.hl-table")

      plex_row = "#dashboard-traffic-#{plex.id}"
      assert text(html, "#{plex_row} td:nth-child(1) > div:first-child") == "plex"
      assert text(html, "#{plex_row} td:nth-child(1) .hl-mono") == "plex.example.dev"
      assert text(html, "#{plex_row} td:nth-child(2)") == "31.7K"
      assert text(html, "#{plex_row} td:nth-child(3)") == "188.2 MB"
      assert text(html, "#{plex_row} td:nth-child(4)") == "11.4 GB"
      assert has_element?(view, "#{plex_row} td:nth-child(5) .text-error-text", "2")

      refute has_element?(view, "#dashboard-traffic-#{gitea.id} .text-error-text")

      assert text(html, "#dashboard-traffic-total td:nth-child(1)") == "All services"
      assert text(html, "#dashboard-traffic-total td:nth-child(2)") == "54.8K"
      assert has_element?(view, "#dashboard-traffic-total td:nth-child(5) .text-error-text", "2")
    end

    test "is absent when Traefik reported nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      send_metrics(view, Map.put(@metrics, :traefik, %{}))

      refute has_element?(view, "#dashboard-traffic")
    end
  end

  describe "activity" do
    test "lists events with their level, source and age", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      for {level, message, source} <- [
            {:info, "gitea redeployed", "deploy"},
            {:warn, "Disk / is above 70%", "infrastructure"},
            {:error, "qbittorrent exited with code 1", "docker"}
          ] do
        send(
          view.pid,
          {:activity_event,
           %{
             level: level,
             message: message,
             source: source,
             timestamp: DateTime.add(DateTime.utc_now(), -360, :second)
           }}
        )
      end

      _ = :sys.get_state(view.pid)
      html = render_clean(view)

      refute has_element?(view, "#dashboard-activity-empty")
      assert has_element?(view, "a#dashboard-all-activity[href='/activity']", "All activity")

      assert has_element?(view, "#dashboard-activity-0 .hl-ink-error[aria-label=Error]")

      assert text(html, "#dashboard-activity-0 .hl-item-title") ==
               "qbittorrent exited with code 1"

      assert text(html, "#dashboard-activity-0 .hl-caps") == "docker"
      assert text(html, "#dashboard-activity-0 .hl-item-meta:last-child") == "6m ago"

      assert has_element?(view, "#dashboard-activity-1 .hl-ink-warning[aria-label=Warning]")
      assert has_element?(view, "#dashboard-activity-2 .hl-ink-success[aria-label=Info]")
    end
  end
end
