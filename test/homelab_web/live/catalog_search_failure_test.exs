defmodule HomelabWeb.CatalogSearchFailureTest do
  @moduledoc """
  A registry search on the Catalog page runs off the page's process, and a registry that
  fails is named with its reason rather than shown as "No results found".
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Catalog.CatalogEntry
  alias HomelabWeb.StagedRegistry

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    prev_catalogs = Application.get_env(:homelab, :application_catalogs)
    prev_registries = Application.get_env(:homelab, :registries)
    Application.put_env(:homelab, :application_catalogs, [])
    Application.put_env(:homelab, :registries, [StagedRegistry])

    on_exit(fn ->
      restore_env(:application_catalogs, prev_catalogs)
      restore_env(:registries, prev_registries)
      Application.delete_env(:homelab, :staged_registry)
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

  defp stage(result), do: Application.put_env(:homelab, :staged_registry, result)

  defp search(view, query) do
    view |> form("#catalog-search-form", %{"query" => query}) |> render_submit()
  end

  test "the page answers events while a registry has not answered", %{conn: conn} do
    stage({:hold, self()})

    {:ok, view, _html} = live(conn, ~p"/catalog")
    search(view, "redis")
    assert_receive {:registry_searching, registry}, 2_000

    # An event sent while the registry is still searching is handled now, not after it.
    click = Task.async(fn -> render_click(view, "switch_tab", %{"tab" => "search"}) end)
    assert {:ok, _html} = Task.yield(click, 2_000)

    assert has_element?(view, "#catalog-search-loading")
    refute has_element?(view, "#catalog-search-empty")

    send(registry, :release)
    render_async(view)

    refute has_element?(view, "#catalog-search-loading")
    assert has_element?(view, "#catalog-search-empty", "No results found")
  end

  test "a registry that returns an error is named with its reason", %{conn: conn} do
    stage({:error, :unreachable})

    {:ok, view, _html} = live(conn, ~p"/catalog")
    search(view, "redis")
    render_async(view)

    refute has_element?(view, "#catalog-search-empty")
    assert has_element?(view, "#catalog-search-error", "Staged Registry")
    assert has_element?(view, "#catalog-search-error", ":unreachable")
    refute has_element?(view, "#catalog-search-loading")
  end

  test "a registry that crashes is named with its reason", %{conn: conn} do
    stage({:raise, "rate limited by the registry"})

    {:ok, view, _html} = live(conn, ~p"/catalog")
    search(view, "redis")
    render_async(view)

    refute has_element?(view, "#catalog-search-empty")
    assert has_element?(view, "#catalog-search-error", "Staged Registry")
    assert has_element?(view, "#catalog-search-error", "rate limited by the registry")
  end

  test "results from the registries that answered are listed beside the failure", %{
    conn: conn
  } do
    Application.put_env(:homelab, :registries, [StagedRegistry, HomelabWeb.CatalogStubRegistry])
    stage({:error, :unreachable})

    {:ok, view, _html} = live(conn, ~p"/catalog")
    search(view, "redis")
    render_async(view)

    assert has_element?(view, "#search-result-0 .hl-item-title", "Redis")
    assert has_element?(view, "#catalog-search-error", "Staged Registry")
    refute has_element?(view, "#catalog-search-empty")
  end

  test "a search that finds nothing still says so", %{conn: conn} do
    stage({:ok, []})

    {:ok, view, _html} = live(conn, ~p"/catalog")
    search(view, "nothing-here")
    render_async(view)

    assert has_element?(view, "#catalog-search-empty", "nothing-here")
    refute has_element?(view, "#catalog-search-error")
  end

  test "a new search clears the previous search's failure", %{conn: conn} do
    stage({:error, :unreachable})

    {:ok, view, _html} = live(conn, ~p"/catalog")
    search(view, "redis")
    render_async(view)
    assert has_element?(view, "#catalog-search-error")

    stage({:ok, [%CatalogEntry{name: "Valkey", source: "staged_registry", full_ref: "valkey:8"}]})

    search(view, "valkey")
    render_async(view)

    refute has_element?(view, "#catalog-search-error")
    assert has_element?(view, "#search-result-0 .hl-item-title", "Valkey")
  end
end
