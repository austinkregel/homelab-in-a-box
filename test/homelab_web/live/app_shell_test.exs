defmodule HomelabWeb.AppShellTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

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

    :ok
  end

  test "the sidebar's top holds the mark, every main destination and the spaces", %{conn: conn} do
    space = insert(:tenant, name: "Media", slug: "media")

    {:ok, view, _html} = live(conn, ~p"/catalog")

    assert has_element?(view, "#app-sidebar.hl-rail > #sidebar-top svg.hl-mark")

    for path <-
          ~w(/ /apps /catalog /workbench /deploy/new /containers /storage /domains /backups /telemetry) do
      assert has_element?(view, ~s(#sidebar-top #sidebar-nav a.hl-nav[href="#{path}"]))
    end

    assert has_element?(view, ~s(#sidebar-nav a#sidebar-spaces[href="/spaces"]))
    assert has_element?(view, ~s(#sidebar-nav a.hl-nav[href="/spaces/#{space.id}"]), "Media")
  end

  test "the current destination is marked and no other is", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/catalog")

    assert has_element?(view, ~s(#sidebar-nav a.hl-nav[href="/catalog"][aria-current="page"]))
    refute has_element?(view, ~s(#sidebar-nav a.hl-nav[href="/apps"][aria-current]))
    refute has_element?(view, ~s(#sidebar-bottom a.hl-nav[aria-current]))
  end

  test "the sidebar's foot holds Activity, Settings, the user, the status and the theme switch",
       %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/catalog")

    assert has_element?(view, ~s(#sidebar-bottom a.hl-nav[href="/activity"]), "Activity")
    assert has_element?(view, ~s(#sidebar-bottom a.hl-nav[href="/settings"]), "Settings")
    assert has_element?(view, "#sidebar-bottom #sidebar-user", user.name)
    assert has_element?(view, ~s(#sidebar-user a#sidebar-sign-out[href="/auth/logout"]))
    assert has_element?(view, ~s(#sidebar-user button#notif-button[aria-label="Notifications"]))
    # Tests start no background services, so there is no monitor to report a status.
    assert has_element?(
             view,
             "#sidebar-bottom #sidebar-status[data-state=unknown]",
             "Status monitor not running"
           )

    for theme <- ~w(system light dark) do
      assert has_element?(
               view,
               ~s(#sidebar-bottom #theme-switch[role="group"] button#theme-#{theme}[data-phx-theme="#{theme}"])
             )
    end
  end

  test "each theme button dispatches the theme change the root layout listens for", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/catalog")

    clicks =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#theme-switch > button")
      |> LazyHTML.attribute("phx-click")
      |> Enum.map(&Jason.decode!/1)

    assert clicks == List.duplicate([["dispatch", %{"event" => "phx:set-theme"}]], 3)
  end

  test "the notifications button counts what is unread", %{conn: conn, user: user} do
    insert(:notification, user: user, title: "Orphan detected", severity: "warning")

    {:ok, view, _html} = live(conn, ~p"/catalog")

    assert has_element?(view, ~s(#notif-button[aria-label="Notifications, 1 unread"]))
    assert has_element?(view, "#notif-button > #notif-count", "1")
  end

  # An ancestor that scrolls on one axis clips on the other, and the panel is wider than the
  # sidebar it opens from.
  test "the sidebar's links scroll and nothing in the sidebar clips the notification panel",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/catalog")

    assert has_element?(view, "#app-sidebar > #sidebar-top.overflow-y-auto #sidebar-nav")
    assert has_element?(view, "#app-sidebar #notif-dropdown")
    refute has_element?(view, "#app-sidebar[class*='overflow'] #notif-dropdown")
    refute has_element?(view, "#app-sidebar [class*='overflow'] #notif-dropdown")
  end

  test "the page renders inside the column of the main area", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/catalog")

    assert has_element?(view, "#app-main.hl-main > .hl-column")
  end
end
