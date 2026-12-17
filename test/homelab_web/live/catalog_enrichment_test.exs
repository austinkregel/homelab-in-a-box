defmodule HomelabWeb.CatalogEnrichmentTest do
  @moduledoc """
  The deploy dialog inspects the chosen image in the background while it shows
  "Inspecting image and scanning repository...". That work belongs to the page and to the
  open dialog: it ends when either closes, and when it crashes the dialog stops inspecting
  and says the inspection failed.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Catalog.CatalogEntry

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    prev_catalogs = Application.get_env(:homelab, :application_catalogs)
    Application.put_env(:homelab, :application_catalogs, [])

    on_exit(fn ->
      if prev_catalogs,
        do: Application.put_env(:homelab, :application_catalogs, prev_catalogs),
        else: Application.delete_env(:homelab, :application_catalogs)

      Application.delete_env(:homelab, :image_inspector_result)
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

  defp stage_inspection(fun), do: Application.put_env(:homelab, :image_inspector_result, fun)

  # Stands in for an inspection that takes as long as the test needs: it reports which
  # process runs it and answers only when released.
  defp stage_blocking_inspection do
    test_pid = self()

    stage_inspection(fn ->
      send(test_pid, {:inspecting, self()})

      receive do
        :release -> {:error, :released}
      end
    end)
  end

  # Mount browses the configured sources in a task, and its answer replaces the curated
  # entries whenever it lands. Waiting for it first keeps it from replacing this one.
  defp open_entry(view, name) do
    entry = %CatalogEntry{name: name, source: "dockerhub", full_ref: "inspect/#{name}:1"}
    render_async(view, ExUnit.configuration()[:timeout])
    send(view.pid, {:curated_loaded, [entry]})
    render_click(view, "switch_tab", %{"tab" => "curated"})
    view |> element("#catalog-entry-#{name}") |> render_click()
  end

  defp await_enrichment(view), do: render_async(view, ExUnit.configuration()[:timeout])

  test "an inspection that crashes ends the indicator and says so", %{conn: conn} do
    stage_inspection(fn -> raise "registry answered 500" end)

    {:ok, view, _html} = live(conn, ~p"/catalog")
    open_entry(view, "crashy")
    await_enrichment(view)

    refute has_element?(view, "#deploy-enriching")
    assert has_element?(view, "#flash-info", "Couldn't inspect that image")
    assert has_element?(view, "#flash-info", "registry answered 500")
    assert has_element?(view, "#deploy-form")
  end

  test "the inspection stops when the page closes", %{conn: conn} do
    stage_blocking_inspection()

    {:ok, view, _html} = live(conn, ~p"/catalog")
    open_entry(view, "slow")
    assert has_element?(view, "#deploy-enriching")

    assert_receive {:inspecting, inspector}
    ref = Process.monitor(inspector)

    # Closing the tab ends the page process with {:shutdown, :closed}. The test's client is
    # linked to it, so the test traps the exit rather than going down with the page.
    Process.flag(:trap_exit, true)
    GenServer.stop(view.pid, {:shutdown, :closed})

    assert_receive {:DOWN, ^ref, :process, ^inspector, {:shutdown, :closed}}, 5_000
  end

  test "closing the dialog stops its inspection", %{conn: conn} do
    stage_blocking_inspection()

    {:ok, view, _html} = live(conn, ~p"/catalog")
    open_entry(view, "slow")

    assert_receive {:inspecting, inspector}
    ref = Process.monitor(inspector)

    render_click(view, "close_deploy", %{})

    assert_receive {:DOWN, ^ref, :process, ^inspector, {:shutdown, :cancel}}, 5_000
    refute has_element?(view, "#deploy-modal-title")
  end
end
