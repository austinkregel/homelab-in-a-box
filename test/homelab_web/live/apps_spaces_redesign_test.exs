defmodule HomelabWeb.AppsSpacesRedesignTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    :ok
  end

  defp no_daisy!(html), do: assert(DaisyClasses.find(html) == [])

  defp ids_in_order(html, selector) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end

  describe "Apps page" do
    setup do
      media = insert(:tenant, name: "Media", slug: "media")
      games = insert(:tenant, name: "Games", slug: "games")

      plex = insert(:app_template, name: "Plex", image: "lscr.io/linuxserver/plex:1.42.2")
      sonarr = insert(:app_template, name: "Sonarr", image: "linuxserver/sonarr")
      qbit = insert(:app_template, name: "qBittorrent", image: "linuxserver/qbittorrent")
      ubuntu = insert(:app_template, name: "Ubuntu", image: "ubuntu:24.04")

      running =
        insert(:deployment,
          tenant: media,
          app_template: plex,
          status: :running,
          external_id: "plex_container",
          domain: "plex.example.test"
        )

      failed =
        insert(:deployment,
          tenant: media,
          app_template: sonarr,
          status: :failed,
          error_message: "image pull failed"
        )

      stopped =
        insert(:deployment, tenant: media, app_template: qbit, status: :stopped, domain: nil)

      games_app =
        insert(:deployment, tenant: games, app_template: ubuntu, status: :running)

      {:ok,
       media: media,
       games: games,
       running: running,
       failed: failed,
       stopped: stopped,
       games_app: games_app}
    end

    test "header counts apps, spaces and each state from the deployments", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/apps")

      no_daisy!(html)
      assert has_element?(view, "#apps-header #apps-count", "4 apps in 2 spaces")
      assert has_element?(view, "#apps-count-running", "2 running")
      assert has_element?(view, "#apps-count-stopped", "1 stopped")
      assert has_element?(view, "#apps-count-failed", "1 failed")
      refute has_element?(view, "#apps-count-pending")
      assert has_element?(view, "a#apps-deploy[href='/catalog']", "Deploy app")
      assert has_element?(view, "#apps-search input#apps-search-input[name=q]")
    end

    test "one bordered list per space, spaces by name, attention first inside each", %{
      conn: conn,
      media: media,
      games: games,
      running: running,
      failed: failed,
      stopped: stopped,
      games_app: games_app
    } do
      {:ok, view, html} = live(conn, ~p"/apps")

      assert ids_in_order(html, ".hl-list[id^=apps-space-]") == [
               "apps-space-#{games.id}",
               "apps-space-#{media.id}"
             ]

      assert has_element?(view, "#apps-space-#{media.id}-head a[href='/spaces/#{media.id}']")
      assert has_element?(view, "#apps-space-#{media.id}-head", "3 apps")
      assert has_element?(view, "#apps-space-#{games.id}-head", "1 app")
      assert has_element?(view, "#apps-space-#{games.id} #app-#{games_app.id}")

      assert ids_in_order(html, "#apps-space-#{media.id} .hl-item") == [
               "app-#{failed.id}",
               "app-#{stopped.id}",
               "app-#{running.id}"
             ]
    end

    test "each row shows its state, image, where it is served and why it failed", %{
      conn: conn,
      running: running,
      failed: failed,
      stopped: stopped
    } do
      {:ok, view, _html} = live(conn, ~p"/apps")

      assert has_element?(view, "#app-#{running.id} .hl-ink-success[aria-label=Running]")
      assert has_element?(view, "#app-#{running.id}-sub", "plex.example.test")
      assert has_element?(view, "#app-#{running.id} .hl-mono", "lscr.io/linuxserver/plex:1.42.2")

      assert has_element?(
               view,
               "#app-#{running.id} a[href='/deployments/#{running.id}']",
               "Plex"
             )

      assert has_element?(view, "#app-#{failed.id} .hl-ink-error[aria-label=Failed]")
      assert has_element?(view, "#app-#{failed.id}-sub", "image pull failed")
      assert has_element?(view, "#app-#{stopped.id} .hl-ink-faint[aria-label=Stopped]")
      refute has_element?(view, "#app-#{stopped.id}-sub")
    end

    test "row menus offer only the actions the state allows", %{
      conn: conn,
      running: running,
      stopped: stopped,
      games_app: games_app
    } do
      {:ok, view, _html} = live(conn, ~p"/apps")

      assert has_element?(view, "#app-#{running.id}-stop")
      assert has_element?(view, "#app-#{running.id}-restart")
      refute has_element?(view, "#app-#{running.id}-start")
      refute has_element?(view, "#app-#{games_app.id}-restart")
      assert has_element?(view, "#app-#{stopped.id}-start")
      refute has_element?(view, "#app-#{stopped.id}-stop")
      assert has_element?(view, "#app-#{stopped.id}-space", "Open Media")
    end

    test "Stop in a row menu stops that app", %{conn: conn, running: running} do
      stub(Homelab.Mocks.Orchestrator, :undeploy, fn _spec -> :ok end)

      {:ok, view, _html} = live(conn, ~p"/apps")
      view |> element("#app-#{running.id}-stop") |> render_click()
      html = render_async(view)

      no_daisy!(html)
      assert html =~ "Plex stopped."
      assert {:ok, %{status: :stopped}} = Homelab.Deployments.get_deployment(running.id)
    end

    test "a space's menu narrows the page to it and back", %{
      conn: conn,
      media: media,
      games: games
    } do
      {:ok, view, _html} = live(conn, ~p"/apps")

      view |> element("#apps-space-#{media.id}-only") |> render_click()
      assert_patched(view, ~p"/apps?space=#{media.id}")

      html = render(view)
      no_daisy!(html)
      refute has_element?(view, "#apps-space-#{games.id}")
      assert has_element?(view, "#apps-space-#{media.id}-all", "Show every space")

      view |> element("#apps-space-#{media.id}-all") |> render_click()
      assert_patched(view, ~p"/apps")
    end

    test "typing in the search box filters by patching the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/apps")

      view |> element("#apps-search") |> render_change(%{"q" => "plex"})

      assert_patched(view, ~p"/apps?q=plex")
    end

    test "a search matching nothing shows the no-match state with a way back", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/apps?q=zzzznope")

      no_daisy!(html)
      assert has_element?(view, "#apps-no-match", "Nothing matches")
      assert has_element?(view, "#apps-no-match a#apps-clear-filters[href='/apps']")
      refute has_element?(view, "#apps-empty")
    end
  end

  describe "Apps page with no deployments" do
    test "shows the empty state and no lists", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/apps")

      no_daisy!(html)
      assert has_element?(view, "#apps-empty", "No apps yet")
      assert has_element?(view, "#apps-count", "No apps")
      refute has_element?(view, ".hl-list")
      refute has_element?(view, "#apps-no-match")
    end
  end

  describe "Spaces page" do
    setup do
      media = insert(:tenant, name: "Media", slug: "media")
      comms = insert(:tenant, name: "Communication", slug: "communication")
      dev = insert(:tenant, name: "Development", slug: "development", status: :suspended)
      idle = insert(:tenant, name: "Idle", slug: "idle")

      insert(:deployment, tenant: media, status: :running)
      insert(:deployment, tenant: media, status: :stopped)
      insert(:deployment, tenant: comms, status: :running)
      insert(:deployment, tenant: comms, status: :failed)

      {:ok, media: media, comms: comms, dev: dev, idle: idle}
    end

    test "header counts spaces and apps", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/spaces")

      no_daisy!(html)
      assert has_element?(view, "#spaces-header #spaces-count", "4 spaces")
      assert has_element?(view, "#spaces-header #spaces-app-count", "4 apps")
      assert has_element?(view, "#spaces-header button#new-space-button", "New space")
    end

    test "every space is one row in one list, by name", %{
      conn: conn,
      media: media,
      comms: comms,
      dev: dev,
      idle: idle
    } do
      {:ok, _view, html} = live(conn, ~p"/spaces")

      assert ids_in_order(html, "#spaces-list > .hl-item") == [
               "space-#{comms.id}",
               "space-#{dev.id}",
               "space-#{idle.id}",
               "space-#{media.id}"
             ]
    end

    test "a row takes the state of the app that most needs attention", %{
      conn: conn,
      media: media,
      comms: comms,
      dev: dev,
      idle: idle
    } do
      {:ok, view, _html} = live(conn, ~p"/spaces")

      assert has_element?(view, "#space-#{comms.id} .hl-ink-error[aria-label=Failed]")
      assert has_element?(view, "#space-#{comms.id}-sub", "1 running · 1 failed")
      assert has_element?(view, "#space-#{comms.id} .hl-mono", "communication")
      assert has_element?(view, "#space-#{comms.id} .hl-item-meta", "2 apps")

      assert has_element?(view, "#space-#{media.id} .hl-ink-success[aria-label=Running]")
      assert has_element?(view, "#space-#{media.id}-sub", "1 running · 1 stopped")

      assert has_element?(view, "#space-#{dev.id} .hl-ink-faint[aria-label=Suspended]")
      assert has_element?(view, "#space-#{dev.id}-sub", "Suspended")
      assert has_element?(view, "#space-#{dev.id} .hl-item-meta", "No apps")

      assert has_element?(view, "#space-#{idle.id} .hl-ink-success[aria-label=Active]")
      refute has_element?(view, "#space-#{idle.id}-sub")
    end

    test "a row's menu opens the space and its apps", %{conn: conn, media: media, idle: idle} do
      {:ok, view, _html} = live(conn, ~p"/spaces")

      assert has_element?(view, "#space-#{media.id}-open", "Open Media")
      assert has_element?(view, "#space-#{media.id}-apps")
      refute has_element?(view, "#space-#{idle.id}-apps")

      view |> element("#space-#{media.id}-apps") |> render_click()
      assert_redirect(view, ~p"/apps?space=#{media.id}")
    end

    test "New space opens a dialog that creates the space", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spaces")
      refute has_element?(view, "#new-space-dialog")

      html = view |> element("#new-space-button") |> render_click()
      no_daisy!(html)
      assert has_element?(view, "#new-space-dialog form#new-space-form")
      assert has_element?(view, "#new-space-dialog button#new-space-submit[form=new-space-form]")

      html =
        view
        |> form("#new-space-form", tenant: %{name: "Identity", slug: "identity"})
        |> render_submit()

      no_daisy!(html)
      refute has_element?(view, "#new-space-dialog")
      assert html =~ "Space &quot;Identity&quot; created."
      identity = Enum.find(Homelab.Tenants.list_tenants(), &(&1.slug == "identity"))
      assert has_element?(view, "#space-#{identity.id}")
    end

    test "the dialog shows a validation error and Cancel closes it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spaces")
      view |> element("#new-space-button") |> render_click()

      html =
        view
        |> form("#new-space-form", tenant: %{name: "Bad", slug: "-nope-"})
        |> render_change()

      no_daisy!(html)
      assert html =~ "must be lowercase alphanumeric"

      view |> element("#new-space-cancel") |> render_click()
      refute has_element?(view, "#new-space-dialog")
    end
  end

  describe "Spaces page with no spaces" do
    test "shows the empty state, whose link opens the dialog", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/spaces")

      no_daisy!(html)
      assert has_element?(view, "#spaces-empty", "No spaces yet")
      refute has_element?(view, "#spaces-list")

      view |> element("#spaces-empty-create") |> render_click()
      assert has_element?(view, "#new-space-dialog")
    end
  end

  describe "Space page" do
    setup do
      space = insert(:tenant, name: "Media", slug: "media")

      logo_template =
        insert(:app_template, name: "Plex", logo_url: "https://example.test/plex.png")

      plain_template = insert(:app_template, name: "Sonarr")

      running =
        insert(:deployment,
          tenant: space,
          app_template: logo_template,
          status: :running,
          external_id: "plex_container",
          domain: "plex.example.test"
        )

      failed =
        insert(:deployment,
          tenant: space,
          app_template: plain_template,
          status: :failed,
          error_message: "Container crashed"
        )

      deploying =
        insert(:deployment, tenant: space, app_template: plain_template, status: :deploying)

      {:ok, space: space, running: running, failed: failed, deploying: deploying}
    end

    test "crumbs, header facts and actions", %{conn: conn, space: space} do
      {:ok, view, html} = live(conn, ~p"/spaces/#{space.id}")

      no_daisy!(html)
      assert has_element?(view, "#space-context a#space-crumb-spaces[href='/spaces']", "Spaces")
      assert has_element?(view, "#space-context strong", "Media")
      assert has_element?(view, "#space-header h1", "Media")
      assert has_element?(view, "#space-header .hl-mono #space-slug", "media")
      assert has_element?(view, "#space-app-count", "3 apps")
      assert has_element?(view, "#space-count-running", "1 running")
      assert has_element?(view, "#space-count-failed", "1 failed")
      assert has_element?(view, "#space-count-deploying", "1 deploying")
      refute has_element?(view, "#space-count-stopped")
      assert has_element?(view, "a#space-deploy-app[href='/catalog']", "Deploy app")
      assert has_element?(view, "#space-menu #space-rename", "Rename space")

      assert has_element?(
               view,
               "#space-menu #space-delete[data-danger][data-confirm]",
               "Delete space"
             )
    end

    test "each app is one row with its state, image, sub-line and menu", %{
      conn: conn,
      space: space,
      running: running,
      failed: failed,
      deploying: deploying
    } do
      {:ok, view, _html} = live(conn, ~p"/spaces/#{space.id}")

      assert has_element?(view, "#space-apps #app-#{running.id} [aria-label=Running]")
      assert has_element?(view, "#app-#{running.id} img[src='https://example.test/plex.png']")
      assert has_element?(view, "#app-#{running.id}-sub", "plex.example.test")
      assert has_element?(view, "#app-#{running.id}-stop")
      assert has_element?(view, "#app-#{running.id}-restart")
      assert has_element?(view, "#app-#{running.id}-details", "Details")

      assert has_element?(view, "#app-#{failed.id} .hl-ink-error[aria-label=Failed]")
      assert has_element?(view, "#app-#{failed.id}-sub", "Container crashed")
      assert has_element?(view, "#app-#{failed.id}-start")

      assert has_element?(view, "#app-#{deploying.id} .hl-ink-info[aria-label=Deploying]")
      refute has_element?(view, "#app-#{deploying.id}-start")
      refute has_element?(view, "#app-#{deploying.id}-stop")
    end

    test "the topology sits below the app list", %{conn: conn, space: space} do
      {:ok, view, _html} = live(conn, ~p"/spaces/#{space.id}")

      assert has_element?(view, "#space-apps ~ #space-topology #space-topology-graph")
    end

    test "Restart in a row menu restarts that app", %{
      conn: conn,
      space: space,
      running: running
    } do
      stub(Homelab.Mocks.Orchestrator, :restart, fn _dep -> :ok end)

      {:ok, view, _html} = live(conn, ~p"/spaces/#{space.id}")
      view |> element("#app-#{running.id}-restart") |> render_click()
      html = render_async(view)

      no_daisy!(html)
      assert html =~ "Plex restarted."
    end

    test "Rename space opens a dialog that renames it", %{conn: conn, space: space} do
      {:ok, view, _html} = live(conn, ~p"/spaces/#{space.id}")

      html = view |> element("#space-rename") |> render_click()
      no_daisy!(html)
      assert has_element?(view, "#rename-space-dialog input#rename-space-name[value=Media]")

      html = view |> form("#rename-space-form", %{name: "Movies"}) |> render_submit()

      no_daisy!(html)
      refute has_element?(view, "#rename-space-dialog")
      assert has_element?(view, "#space-header h1", "Movies")
      assert {:ok, %{name: "Movies"}} = Homelab.Tenants.get_tenant(space.id)
    end

    test "Cancel closes the rename dialog", %{conn: conn, space: space} do
      {:ok, view, _html} = live(conn, ~p"/spaces/#{space.id}")

      view |> element("#space-rename") |> render_click()
      view |> element("#rename-space-cancel") |> render_click()

      refute has_element?(view, "#rename-space-dialog")
    end

    test "Delete space is refused while it holds apps", %{conn: conn, space: space} do
      {:ok, view, _html} = live(conn, ~p"/spaces/#{space.id}")

      html = view |> element("#space-delete") |> render_click()

      assert html =~ "Move or delete this space"
      assert {:ok, _} = Homelab.Tenants.get_tenant(space.id)
    end
  end

  describe "Space page with no apps" do
    test "shows the empty state and no list or topology", %{conn: conn} do
      space = insert(:tenant, name: "Empty", slug: "empty")

      {:ok, view, html} = live(conn, ~p"/spaces/#{space.id}")

      no_daisy!(html)
      assert has_element?(view, "#space-empty", "No apps deployed yet")
      assert has_element?(view, "#space-empty a#space-empty-catalog[href='/catalog']")
      assert has_element?(view, "#space-app-count", "No apps")
      refute has_element?(view, "#space-apps")
      refute has_element?(view, "#space-topology")
    end

    test "Delete space in the menu deletes it", %{conn: conn} do
      space = insert(:tenant, name: "Empty", slug: "empty")

      {:ok, view, _html} = live(conn, ~p"/spaces/#{space.id}")
      view |> element("#space-delete") |> render_click()

      assert_redirect(view, ~p"/")
      assert {:error, :not_found} = Homelab.Tenants.get_tenant(space.id)
    end
  end
end
