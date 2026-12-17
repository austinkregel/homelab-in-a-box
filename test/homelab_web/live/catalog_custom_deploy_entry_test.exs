defmodule HomelabWeb.CatalogCustomDeployEntryTest do
  @moduledoc """
  A custom image's deploy dialog describes that image only. The catalog entry an earlier
  dialog was opened for, and its documentation links, do not carry over to it.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Catalog.CatalogEntry

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    prev_catalogs = Application.get_env(:homelab, :application_catalogs)
    Application.put_env(:homelab, :application_catalogs, [])

    on_exit(fn ->
      if prev_catalogs,
        do: Application.put_env(:homelab, :application_catalogs, prev_catalogs),
        else: Application.delete_env(:homelab, :application_catalogs)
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

  test "deploying a custom image drops the previously selected entry's docs links", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/catalog")
    # Mount loads the (empty) configured sources in a task; once it has answered it can no
    # longer replace the entry sent below.
    render_async(view, ExUnit.configuration()[:timeout])

    entry = %CatalogEntry{
      name: "documented",
      source: "dockerhub",
      full_ref: "documented/app:1",
      project_url: "https://example.test/documented"
    }

    send(view.pid, {:curated_loaded, [entry]})
    render_click(view, "switch_tab", %{"tab" => "curated"})
    view |> element("#catalog-entry-documented") |> render_click()
    render_async(view, ExUnit.configuration()[:timeout])
    assert has_element?(view, "#deploy-docs a[href='https://example.test/documented']")

    render_click(view, "switch_tab", %{"tab" => "custom"})

    view
    |> form("#custom-deploy-form", %{"image" => "nginx", "tag" => "1.27", "name" => "My Proxy"})
    |> render_submit()

    assert has_element?(view, "#deploy-modal-title", "Deploy My Proxy")
    refute has_element?(view, "#deploy-docs")
  end
end
