defmodule HomelabWeb.CatalogCuratedLoadTest do
  @moduledoc """
  The curated view keeps loading, loaded with nothing, and failed apart, and loading it
  does not stop the page answering events.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Catalog.CatalogEntry
  alias HomelabWeb.CatalogStagedSource

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    prev_catalogs = Application.get_env(:homelab, :application_catalogs)
    Application.put_env(:homelab, :application_catalogs, [CatalogStagedSource])

    on_exit(fn ->
      if prev_catalogs,
        do: Application.put_env(:homelab, :application_catalogs, prev_catalogs),
        else: Application.delete_env(:homelab, :application_catalogs)

      Application.delete_env(:homelab, :catalog_staged_source)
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

  defp stage(result), do: Application.put_env(:homelab, :catalog_staged_source, result)

  defp open_curated(conn) do
    {:ok, view, _html} = live(conn, ~p"/catalog")
    view |> element("#catalog-tab-curated") |> render_click()
    view
  end

  describe "while a source has not answered" do
    test "the page answers events and shows the loading state", %{conn: conn} do
      stage({:hold, self()})

      {:ok, view, _html} = live(conn, ~p"/catalog")
      assert_receive {:catalog_browsing, source}, 2_000

      # An event sent while the source is still browsing is handled now, not after it.
      click = Task.async(fn -> view |> element("#catalog-tab-curated") |> render_click() end)
      assert {:ok, _html} = Task.yield(click, 2_000)

      assert has_element?(view, "#catalog-curated-loading")
      refute has_element?(view, "#catalog-curated-none")

      send(source, :release)
      render_async(view)

      refute has_element?(view, "#catalog-curated-loading")
      assert has_element?(view, "#catalog-curated-none")
    end
  end

  describe "once the sources have answered" do
    test "nothing listed is said, not shown as loading", %{conn: conn} do
      stage({:ok, []})
      view = open_curated(conn)
      render_async(view)

      assert has_element?(view, "#catalog-curated-none")
      refute has_element?(view, "#catalog-curated-loading")
      refute has_element?(view, "#catalog-curated-error")
    end

    test "a source that returns an error is named with its reason", %{conn: conn} do
      stage({:error, :unreachable})
      view = open_curated(conn)
      render_async(view)

      assert has_element?(view, "#catalog-curated-error", "Staged Source")
      assert has_element?(view, "#catalog-curated-error", ":unreachable")
      refute has_element?(view, "#catalog-curated-loading")
      refute has_element?(view, "#catalog-curated-none")
    end

    test "a source that crashes is named with its reason", %{conn: conn} do
      stage({:raise, "catalog index is corrupt"})
      view = open_curated(conn)
      render_async(view)

      assert has_element?(view, "#catalog-curated-error", "Staged Source")
      assert has_element?(view, "#catalog-curated-error", "catalog index is corrupt")
      refute has_element?(view, "#catalog-curated-loading")
    end

    test "entries are listed", %{conn: conn} do
      stage(
        {:ok,
         [
           %CatalogEntry{
             name: "Jellyfin",
             source: "staged_source",
             full_ref: "jellyfin/jellyfin:latest",
             categories: ["Media"]
           }
         ]}
      )

      view = open_curated(conn)
      render_async(view)

      assert has_element?(view, "#catalog-curated", "Jellyfin")
      refute has_element?(view, "#catalog-curated-loading")
      refute has_element?(view, "#catalog-curated-none")
      refute has_element?(view, "#catalog-curated-error")
    end
  end
end
