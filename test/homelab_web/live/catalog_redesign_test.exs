defmodule HomelabWeb.CatalogRedesignTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Catalog.CatalogEntry
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    prev_catalogs = Application.get_env(:homelab, :application_catalogs)
    prev_registries = Application.get_env(:homelab, :registries)
    Application.put_env(:homelab, :application_catalogs, [])

    on_exit(fn ->
      restore_env(:application_catalogs, prev_catalogs)
      restore_env(:registries, prev_registries)
    end)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:homelab, key)
  defp restore_env(key, value), do: Application.put_env(:homelab, key, value)

  defp assert_no_daisy(html), do: assert(DaisyClasses.find(html) == [])

  defp has?(html, selector) do
    html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.any?()
  end

  defp entry(attrs), do: struct(CatalogEntry, Map.merge(%{source: "dockerhub"}, attrs))

  # Mount browses the configured sources in a task, and its answer replaces the curated
  # entries whenever it lands. Waiting for it first keeps it from replacing these.
  defp open_curated(view, entries) do
    render_async(view, ExUnit.configuration()[:timeout])
    send(view.pid, {:curated_loaded, entries})
    html = render_click(view, "switch_tab", %{"tab" => "curated"})
    _ = :sys.get_state(view.pid)
    html
  end

  describe "page frame" do
    test "opens on the search view under the page header", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/catalog")

      assert has_element?(view, "#catalog-header h1", "Catalog")
      assert has_element?(view, "#catalog-tabs[role=tablist]")
      assert has_element?(view, "#catalog-tab-search[aria-selected=true]")
      assert has_element?(view, "#catalog-tab-custom[aria-selected=false]")
      assert has_element?(view, "#catalog-tab-curated[aria-selected=false]")
      assert has_element?(view, "#catalog-search-form")
      assert has_element?(view, "#catalog-search-registry option[value='']", "All registries")
      assert has_element?(view, "#catalog-search-query[placeholder='Search images...']")
      refute has_element?(view, "#catalog-apps-shown")
      refute has_element?(view, "#catalog-show-all-registries")
      assert_no_daisy(html)
    end

    test "the Custom option shows the custom image form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      html = view |> element("#catalog-tab-custom") |> render_click()

      assert has_element?(view, "#catalog-tab-custom[aria-selected=true]")
      assert has_element?(view, "#custom-deploy-form input[name=image]")
      assert has_element?(view, "#custom-deploy-form input[name=tag]")
      assert has_element?(view, "#custom-deploy-form input[name=name]")
      assert has_element?(view, "#custom-deploy-submit[type=submit]")
      refute has_element?(view, "#catalog-search-form")
      assert_no_daisy(html)
    end
  end

  describe "search" do
    setup do
      Application.put_env(:homelab, :registries, [HomelabWeb.CatalogStubRegistry])
      :ok
    end

    test "shows the spinner while a search runs", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      html = render_click(view, "search", %{"query" => "redis", "registry" => ""})

      assert has?(html, "#catalog-search-loading[role=status]")
      refute has?(html, "#catalog-search-results")
      assert_no_daisy(html)
    end

    test "lists each result as a row with its source, namespace and popularity", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      view |> form("#catalog-search-form", %{"query" => "redis"}) |> render_submit()
      html = render_async(view)

      refute has_element?(view, "#catalog-search-loading")
      assert has_element?(view, "#search-result-0 .hl-item-title", "Redis")
      assert has_element?(view, "#search-result-0-source", "Stub Registry")
      assert has_element?(view, "#search-result-0-namespace", "library")
      assert has_element?(view, "#search-result-0-popularity", "1000")
      assert has_element?(view, "#search-result-0-popularity", "5000")
      assert has_element?(view, "#search-result-1 .hl-item-sub", "No description")
      refute has_element?(view, "#search-result-1-popularity span")
      assert_no_daisy(html)
    end

    test "a result row opens the deploy dialog", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")
      send(view.pid, {:do_search, "redis", nil})
      render_async(view)

      view |> element("#search-result-0") |> render_click()

      assert has_element?(view, "#deploy-modal-title", "Deploy Redis")
    end

    test "says so when nothing matches", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      view |> form("#catalog-search-form", %{"query" => "nothing-here"}) |> render_submit()
      html = render_async(view)

      assert has_element?(view, "#catalog-search-empty", "No results found")
      assert has_element?(view, "#catalog-search-empty", "nothing-here")
      refute has_element?(view, "#catalog-search-results")
      assert_no_daisy(html)
    end
  end

  describe "curated" do
    test "with no catalog source, says so and links to Search and Custom", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      html = view |> element("#catalog-tab-curated") |> render_click()

      assert has_element?(view, "#catalog-curated-empty", "No catalog sources configured")
      assert has_element?(view, "#catalog-curated-empty a[phx-value-tab=search]", "Search")
      assert has_element?(view, "#catalog-curated-empty a[phx-value-tab=custom]", "Custom")
      refute has_element?(view, "#catalog-apps-shown")
      assert_no_daisy(html)

      view |> element("#catalog-curated-empty a[phx-value-tab=custom]") |> render_click()
      assert has_element?(view, "#custom-deploy-form")
    end

    test "with a source configured that lists nothing, says so once it answered", %{
      conn: conn
    } do
      Application.put_env(:homelab, :application_catalogs, [HomelabWeb.CatalogStubSource])
      {:ok, view, _html} = live(conn, ~p"/catalog")

      view |> element("#catalog-tab-curated") |> render_click()
      html = render_async(view)

      assert has_element?(view, "#catalog-curated-none", "The catalog sources list no apps")
      refute has_element?(view, "#catalog-curated-loading")
      refute has_element?(view, "#catalog-curated-empty")
      assert_no_daisy(html)
    end

    test "with a source configured that has not answered, shows the loading state", %{
      conn: conn
    } do
      Application.put_env(:homelab, :application_catalogs, [HomelabWeb.CatalogStagedSource])
      Application.put_env(:homelab, :catalog_staged_source, {:hold, self()})
      on_exit(fn -> Application.delete_env(:homelab, :catalog_staged_source) end)

      {:ok, view, _html} = live(conn, ~p"/catalog")
      assert_receive {:catalog_browsing, source}, 2_000

      html = view |> element("#catalog-tab-curated") |> render_click()

      assert has_element?(view, "#catalog-curated-loading", "Loading curated catalog")
      refute has_element?(view, "#catalog-curated-empty")
      assert_no_daisy(html)

      send(source, :release)
      render_async(view)
    end

    test "groups apps by category, each row with its source and what it needs", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      html =
        open_curated(view, [
          entry(%{
            name: "Jellyfin",
            full_ref: "jellyfin/jellyfin:latest",
            namespace: "jellyfin",
            description: "Media server",
            categories: ["Media"],
            required_ports: [%{"internal" => "8096"}],
            required_volumes: [%{"path" => "/config"}, %{"path" => "/media"}]
          }),
          entry(%{
            name: "Grafana",
            full_ref: "grafana/grafana:latest",
            description: "Dashboards",
            categories: ["Monitoring - Tools"],
            required_ports: [%{"internal" => "3000"}]
          }),
          entry(%{
            name: "Plain",
            full_ref: "plain:latest",
            categories: ["Monitoring - Tools"]
          })
        ])

      assert has_element?(view, "#catalog-apps-shown", "3 of 3 apps shown")
      assert has_element?(view, "#catalog-category-media .hl-list-head", "Media")
      assert has_element?(view, "#catalog-category-media .hl-list-head", "1 app")
      assert has_element?(view, "#catalog-category-tools .hl-list-head", "2 apps")

      assert has_element?(view, "#catalog-entry-jellyfin .hl-item-title", "Jellyfin")
      assert has_element?(view, "#catalog-entry-jellyfin .hl-item-sub", "Media server")
      assert has_element?(view, "#catalog-entry-jellyfin-source", "jellyfin")
      assert has_element?(view, "#catalog-entry-jellyfin-counts", "1 port · 2 volumes")
      assert has_element?(view, "#catalog-entry-grafana-counts", "1 port")
      refute has_element?(view, "#catalog-entry-grafana-counts", "volume")
      refute has_element?(view, "#catalog-entry-plain-counts", "port")
      refute has_element?(view, "#catalog-entry-plain-counts", "volume")
      assert has_element?(view, "#catalog-entry-plain .hl-item-sub", "No description available")
      assert_no_daisy(html)
    end

    test "Show all registries adds apps from registries that are not configured", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      open_curated(view, [
        entry(%{name: "Nextcloud", full_ref: "nextcloud:latest", categories: ["Cloud"]}),
        entry(%{
          name: "PrivateApp",
          source: "ghcr",
          full_ref: "ghcr.io/private-org/app:latest",
          categories: ["Cloud"]
        })
      ])

      assert has_element?(view, "#catalog-apps-shown", "1 of 2 apps shown")
      assert has_element?(view, "#catalog-show-all-registries[aria-pressed=false]")
      refute has_element?(view, "#catalog-entry-privateapp")

      html = view |> element("#catalog-show-all-registries") |> render_click()

      assert has_element?(view, "#catalog-apps-shown", "2 of 2 apps shown")

      assert has_element?(
               view,
               "#catalog-show-all-registries[aria-pressed=true]",
               "Showing all registries"
             )

      assert has_element?(view, "#catalog-entry-privateapp-locked", "GHCR not configured")
      refute has_element?(view, "#catalog-entry-nextcloud-locked")
      assert_no_daisy(html)
    end

    test "a row opens the deploy dialog for that app", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      open_curated(view, [
        entry(%{name: "Mealie", full_ref: "mealie:latest", categories: ["Food"]})
      ])

      html = view |> element("#catalog-entry-mealie") |> render_click()

      assert has_element?(view, "#deploy-modal-title", "Deploy Mealie")
      assert has?(html, "#deploy-enriching[role=status]")
      assert_no_daisy(html)
    end
  end

  describe "deploy dialog" do
    setup %{conn: conn} do
      tenant = insert(:tenant)

      template =
        insert(:app_template,
          name: "Vaultwarden",
          slug: "vaultwarden",
          version: "1.32.0",
          exposure_mode: :public,
          ports: [
            %{"internal" => "80", "external" => "8080", "description" => "Web", "role" => "web"}
          ],
          volumes: [%{"container_path" => "/data", "description" => "Vault", "optional" => true}],
          default_env: %{"DOMAIN" => "https://vault.example.com"},
          required_env: ["ADMIN_TOKEN"]
        )

      {:ok, view, html} = live(conn, ~p"/catalog?template=#{template.id}")
      {:ok, view: view, html: html, tenant: tenant}
    end

    test "renders the template's ports, volumes, access and environment", %{
      view: view,
      html: html
    } do
      assert has_element?(view, "#deploy-modal-panel[role=dialog][aria-modal=true]")
      assert has_element?(view, "#deploy-modal-title", "Deploy Vaultwarden")
      assert has_element?(view, "#deploy-version", "v1.32.0")
      assert has_element?(view, "#deploy-exposure.hl-warning", "Public")
      assert has_element?(view, "#deploy-port-0 .hl-tag.hl-warning", "required")
      assert has_element?(view, "#deploy-port-0 input[name='ports[0][external]'][value='8080']")
      assert has_element?(view, "#deploy-port-0", "reached through Traefik")
      assert has_element?(view, "#deploy-volume-0 .hl-tag", "optional")
      refute has_element?(view, "#deploy-volume-0 .hl-tag.hl-warning")
      assert has_element?(view, "#deploy-space option", "Select a space...")
      assert has_element?(view, "#deploy-domain[placeholder='vaultwarden.yourdomain.com']")
      assert has_element?(view, "#deploy-access option[value=host_network]")
      assert has_element?(view, "#deploy-required-env input[name='env_overrides[ADMIN_TOKEN]']")
      assert has_element?(view, "#deploy-default-env input[name='env_overrides[DOMAIN]']")
      assert has_element?(view, "#deploy-submit[type=submit][form=deploy-form]")
      assert_no_daisy(html)
    end

    test "Add port and Add volume append rows", %{view: view} do
      view |> element("#deploy-add-port") |> render_click()
      html = view |> element("#deploy-add-volume") |> render_click()

      assert has_element?(view, "#deploy-port-1")
      assert has_element?(view, "#deploy-volume-1")
      assert_no_daisy(html)
    end

    test "Cancel closes the dialog", %{view: view} do
      view |> element("#deploy-cancel") |> render_click()
      refute has_element?(view, "#deploy-modal")
    end

    test "submitting the form deploys and closes the dialog", %{view: view, tenant: tenant} do
      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:ok, "svc_1"} end)
      |> stub(:get_service, fn _id -> {:error, :not_found} end)

      html =
        view
        |> form("#deploy-form", %{
          "tenant_id" => to_string(tenant.id),
          "exposure_mode" => "service",
          "env_overrides" => %{"ADMIN_TOKEN" => "secret"}
        })
        |> render_submit()

      refute has_element?(view, "#deploy-modal")
      assert html =~ "Vaultwarden deployment started!"
    end

    test "points to the docs when nothing was detected", %{view: view} do
      docs_entry =
        entry(%{
          name: "Vaultwarden",
          full_ref: "vaultwarden/server:latest",
          setup_url: "https://docs.example.com/setup",
          project_url: "https://github.com/example/vaultwarden"
        })

      # The repo scanner finds the setup guide; the image has no ports or volumes. A
      # successful scan is cached in :persistent_term by source and name, so the cache
      # entry is erased with the staged answer.
      Application.put_env(
        :homelab,
        :repo_scanner_result,
        {:ok, %{setup_url: docs_entry.setup_url}}
      )

      on_exit(fn ->
        Application.delete_env(:homelab, :repo_scanner_result)
        :persistent_term.erase({:enrichment, docs_entry.source, docs_entry.name})
      end)

      selected = %{docs_entry | setup_url: nil}

      render_click(view, "select_entry", %{
        "entry" => selected |> Map.from_struct() |> Jason.encode!()
      })

      html = render_async(view, ExUnit.configuration()[:timeout])

      assert has_element?(view, "#deploy-docs.hl-notice", "No ports or volumes auto-detected")
      assert has_element?(view, "#deploy-setup-guide[href='https://docs.example.com/setup']")

      assert has_element?(
               view,
               "#deploy-project-page[href='https://github.com/example/vaultwarden']"
             )

      assert_no_daisy(html)
    end
  end
end
