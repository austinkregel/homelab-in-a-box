defmodule HomelabWeb.CatalogDeployExposureIconTest do
  @moduledoc """
  The catalog's quick deploy takes its access only from what the dialog posted, and a
  row without a logo shows its app's icon whatever the capitalisation of its name.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Catalog.CatalogEntry
  alias Homelab.Deployments.Deployment
  alias Homelab.Repo
  alias HomelabWeb.CatalogStagedSource

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    prev_catalogs = Application.get_env(:homelab, :application_catalogs)
    Application.put_env(:homelab, :application_catalogs, [CatalogStagedSource])
    Application.put_env(:homelab, :catalog_staged_source, {:ok, []})

    on_exit(fn ->
      if prev_catalogs,
        do: Application.put_env(:homelab, :application_catalogs, prev_catalogs),
        else: Application.delete_env(:homelab, :application_catalogs)

      Application.delete_env(:homelab, :catalog_staged_source)
    end)

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)

    Homelab.Mocks.Orchestrator
    |> stub(:deploy, fn _spec -> {:ok, "svc_1"} end)
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:error, :not_found} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    %{tenant: insert(:tenant)}
  end

  describe "quick deploy access" do
    setup do
      %{template: insert(:app_template, exposure_mode: :sso_protected, ports: [], volumes: [])}
    end

    test "a deploy that posts no access is refused, not deployed public", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/catalog?template=#{template.id}")

      render_click(view, "deploy", %{"tenant_id" => to_string(tenant.id)})

      assert Repo.all(Deployment) == []
      assert has_element?(view, "#flash-error", "access")
      assert has_element?(view, "#deploy-form")
    end

    test "the dialog's own submit deploys with the access it shows", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      Homelab.Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
      {:ok, view, _html} = live(conn, ~p"/catalog?template=#{template.id}")

      view
      |> form("#deploy-form", %{"tenant_id" => to_string(tenant.id)})
      |> render_submit()

      assert [deployment] = Repo.all(Deployment)
      assert deployment.exposure_mode_override == "sso_protected"
    end
  end

  describe "row icons" do
    test "a row without a logo shows its app's icon for a capitalised name", %{conn: conn} do
      Application.put_env(
        :homelab,
        :catalog_staged_source,
        {:ok,
         [
           %CatalogEntry{name: "Jellyfin", source: "curated", full_ref: "jellyfin/jellyfin"},
           %CatalogEntry{
             name: "Uptime Kuma",
             source: "curated",
             full_ref: "louislam/uptime-kuma"
           },
           %CatalogEntry{name: "Plex", source: "curated", full_ref: "plexinc/pms-docker"}
         ]}
      )

      {:ok, view, _html} = live(conn, ~p"/catalog")
      view |> element("#catalog-tab-curated") |> render_click()
      render_async(view)

      assert has_element?(view, "#catalog-entry-jellyfin .hero-film")
      assert has_element?(view, "#catalog-entry-uptimekuma .hero-chart-bar")
      # An app with no icon of its own keeps the generic one.
      assert has_element?(view, "#catalog-entry-plex .hero-cube")
    end
  end
end
