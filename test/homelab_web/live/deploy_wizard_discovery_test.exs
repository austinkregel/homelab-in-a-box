defmodule HomelabWeb.DeployWizardDiscoveryTest do
  @moduledoc """
  The config step inspects the chosen image in the background while the header says
  "Discovering…". That work belongs to the page: it ends when the page closes, and when
  it crashes the page stops discovering and says the inspection failed.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)
    on_exit(fn -> Application.delete_env(:homelab, :image_inspector_result) end)

    %{template: insert(:app_template, image: "discover/app:1", ports: [], volumes: [])}
  end

  defp stage_inspection(fun), do: Application.put_env(:homelab, :image_inspector_result, fun)

  defp await_discovery(view), do: render_async(view, ExUnit.configuration()[:timeout])

  test "discovery stops when the page closes", %{conn: conn, template: template} do
    test_pid = self()

    stage_inspection(fn ->
      send(test_pid, {:inspecting, self()})

      receive do
        :release -> {:error, :released}
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
    assert has_element?(view, "#wizard-discovering")

    assert_receive {:inspecting, inspector}
    ref = Process.monitor(inspector)

    # Closing the tab ends the page process with {:shutdown, :closed}. The test's client is
    # linked to it, so the test traps the exit rather than going down with the page.
    Process.flag(:trap_exit, true)
    GenServer.stop(view.pid, {:shutdown, :closed})

    # The inspection is ended by the page closing, not by finishing or timing out.
    receive do
      {:DOWN, ^ref, :process, ^inspector, reason} -> assert reason == {:shutdown, :closed}
    end
  end

  test "a discovery that crashes ends the indicator and says so", %{
    conn: conn,
    template: template
  } do
    stage_inspection(fn -> raise "registry answered 500" end)

    {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
    await_discovery(view)

    refute has_element?(view, "#wizard-discovering")
    assert has_element?(view, "#flash-info", "Couldn't inspect that image")
    assert has_element?(view, "#flash-info", "registry answered 500")
    assert has_element?(view, "#wizard-ports")
  end
end
