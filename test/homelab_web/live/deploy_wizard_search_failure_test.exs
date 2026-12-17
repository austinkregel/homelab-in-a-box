defmodule HomelabWeb.DeployWizardSearchFailureTest do
  @moduledoc """
  The New deployment wizard's registry search, catalog load and companion search run off
  the page's process, and a registry or catalog source that fails is named with its
  reason rather than shown as having nothing.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Catalog.CatalogEntry
  alias HomelabWeb.CatalogStagedSource
  alias HomelabWeb.StagedRegistry

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)

    prev_catalogs = Application.get_env(:homelab, :application_catalogs)
    prev_registries = Application.get_env(:homelab, :registries)
    Application.put_env(:homelab, :application_catalogs, [CatalogStagedSource])
    Application.put_env(:homelab, :registries, [StagedRegistry])

    on_exit(fn ->
      restore_env(:application_catalogs, prev_catalogs)
      restore_env(:registries, prev_registries)
      Application.delete_env(:homelab, :staged_registry)
      Application.delete_env(:homelab, :catalog_staged_source)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:homelab, key)
  defp restore_env(key, value), do: Application.put_env(:homelab, key, value)

  defp stage_registry(result), do: Application.put_env(:homelab, :staged_registry, result)
  defp stage_catalog(result), do: Application.put_env(:homelab, :catalog_staged_source, result)

  defp open_app_step(conn) do
    {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")
    view
  end

  defp search(view, query) do
    view |> form("#wizard-search-form", %{"query" => query}) |> render_submit()
  end

  defp load_catalog(view) do
    view |> element("#wizard-catalog [phx-click=load_curated]") |> render_click()
  end

  # An event the page handles without side effects worth noticing, to show the page's
  # process is free to answer.
  defp poke(view), do: render_click(view, "advanced_changed", %{"advanced" => %{}})

  defp open_config_step(conn) do
    template = insert(:app_template, name: "Gitea", slug: "gitea", image: "gitea/gitea:1.23")
    {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
    # The companion search only renders once the page's image discovery has finished.
    render_async(view, ExUnit.configuration()[:timeout])
    view
  end

  defp companion_search(view, query) do
    render_click(view, "companion_search", %{"value" => query})
  end

  describe "registry search" do
    test "the page answers events while a registry has not answered", %{conn: conn} do
      stage_registry({:hold, self()})
      view = open_app_step(conn)

      search(view, "redis")
      assert_receive {:registry_searching, registry}, 2_000

      poke_task = Task.async(fn -> poke(view) end)
      assert {:ok, _html} = Task.yield(poke_task, 2_000)
      assert has_element?(view, "#wizard-search-loading")

      send(registry, :release)
      render_async(view)
      refute has_element?(view, "#wizard-search-loading")
    end

    test "a registry that returns an error is named with its reason", %{conn: conn} do
      stage_registry({:error, :unreachable})
      view = open_app_step(conn)

      search(view, "redis")
      render_async(view)

      assert has_element?(view, "#wizard-search-error", "Staged Registry")
      assert has_element?(view, "#wizard-search-error", ":unreachable")
      refute has_element?(view, "#wizard-search-loading")
    end

    test "a registry that crashes is named with its reason", %{conn: conn} do
      stage_registry({:raise, "rate limited by the registry"})
      view = open_app_step(conn)

      search(view, "redis")
      render_async(view)

      assert has_element?(view, "#wizard-search-error", "rate limited by the registry")
    end

    test "results from the registries that answered are listed beside the failure", %{
      conn: conn
    } do
      Application.put_env(:homelab, :registries, [StagedRegistry, HomelabWeb.CatalogStubRegistry])
      stage_registry({:error, :unreachable})
      view = open_app_step(conn)

      search(view, "redis")
      render_async(view)

      assert has_element?(view, "#wizard-result-0", "Redis")
      assert has_element?(view, "#wizard-search-error", "Staged Registry")
    end

    test "clearing the field drops a search still in flight", %{conn: conn} do
      stage_registry({:hold, self()})
      view = open_app_step(conn)

      search(view, "redis")
      assert_receive {:registry_searching, _registry}, 2_000

      search(view, "")
      render_async(view)

      refute has_element?(view, "#wizard-search-loading")
      refute has_element?(view, "#wizard-search-error")
      refute has_element?(view, "#wizard-search-results")
    end

    test "a new search clears the previous search's failure", %{conn: conn} do
      stage_registry({:error, :unreachable})
      view = open_app_step(conn)
      search(view, "redis")
      render_async(view)
      assert has_element?(view, "#wizard-search-error")

      stage_registry(
        {:ok, [%CatalogEntry{name: "Valkey", source: "staged_registry", full_ref: "valkey:8"}]}
      )

      search(view, "valkey")
      render_async(view)

      refute has_element?(view, "#wizard-search-error")
      assert has_element?(view, "#wizard-result-0", "Valkey")
    end
  end

  describe "catalog" do
    test "the page answers events while a source has not answered", %{conn: conn} do
      stage_catalog({:hold, self()})
      view = open_app_step(conn)

      load_catalog(view)
      assert_receive {:catalog_browsing, source}, 2_000

      poke_task = Task.async(fn -> poke(view) end)
      assert {:ok, _html} = Task.yield(poke_task, 2_000)
      assert has_element?(view, "#wizard-catalog-loading")

      send(source, :release)
      render_async(view)
      refute has_element?(view, "#wizard-catalog-loading")
    end

    test "a source that returns an error is named with its reason", %{conn: conn} do
      stage_catalog({:error, :unreachable})
      view = open_app_step(conn)

      load_catalog(view)
      render_async(view)

      assert has_element?(view, "#wizard-catalog-error", "Staged Source")
      assert has_element?(view, "#wizard-catalog-error", ":unreachable")
      refute has_element?(view, "#wizard-catalog-loading")
      refute has_element?(view, "#wizard-catalog-none")
    end

    test "a source that crashes is named with its reason", %{conn: conn} do
      stage_catalog({:raise, "catalog index is corrupt"})
      view = open_app_step(conn)

      load_catalog(view)
      render_async(view)

      assert has_element?(view, "#wizard-catalog-error", "catalog index is corrupt")
    end

    test "sources that list nothing say so instead of offering to load again", %{conn: conn} do
      stage_catalog({:ok, []})
      view = open_app_step(conn)

      load_catalog(view)
      render_async(view)

      assert has_element?(view, "#wizard-catalog-none")
      refute has_element?(view, "#wizard-catalog-error")
      refute has_element?(view, "#wizard-catalog [phx-click=load_curated]")
    end

    test "entries are listed", %{conn: conn} do
      stage_catalog(
        {:ok, [%CatalogEntry{name: "Jellyfin", source: "staged_source", full_ref: "jellyfin:1"}]}
      )

      view = open_app_step(conn)
      load_catalog(view)
      render_async(view)

      assert has_element?(view, "#wizard-catalog-entry-0", "Jellyfin")
      refute has_element?(view, "#wizard-catalog-error")
      refute has_element?(view, "#wizard-catalog-none")
    end
  end

  describe "companion search" do
    test "the page answers events while a registry has not answered", %{conn: conn} do
      stage_registry({:hold, self()})
      view = open_config_step(conn)

      companion_search(view, "redis")
      assert_receive {:registry_searching, registry}, 2_000

      poke_task = Task.async(fn -> poke(view) end)
      assert {:ok, _html} = Task.yield(poke_task, 2_000)

      send(registry, :release)
      render_async(view)
      assert has_element?(view, "#wizard-companion-none")
    end

    test "clearing the field drops a search still in flight", %{conn: conn} do
      stage_registry({:hold, self()})
      view = open_config_step(conn)

      companion_search(view, "redis")
      assert_receive {:registry_searching, _registry}, 2_000

      companion_search(view, "")
      render_async(view)

      refute has_element?(view, "#wizard-companion-error")
      refute has_element?(view, "#wizard-companion-none")
      refute has_element?(view, "#wizard-companion-results")
    end

    test "a registry that returns an error is named with its reason", %{conn: conn} do
      stage_registry({:error, :unreachable})
      view = open_config_step(conn)

      companion_search(view, "redis")
      render_async(view)

      refute has_element?(view, "#wizard-companion-none")
      assert has_element?(view, "#wizard-companion-error", "Staged Registry")
      assert has_element?(view, "#wizard-companion-error", ":unreachable")
    end
  end
end
