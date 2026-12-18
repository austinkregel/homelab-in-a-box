defmodule HomelabWeb.SetupOrchestratorTest do
  @moduledoc """
  The setup wizard's orchestrator step starts on the orchestrator in effect, and says so
  when the daemon cannot be asked which one that is, rather than offering a default.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Config
  alias Homelab.Settings

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    original = Application.get_env(:homelab, :orchestrator)
    original_client = Application.get_env(:homelab, :docker_client)
    # Nothing pins one, as in production (config/config.exs).
    Application.put_env(:homelab, :orchestrator, nil)
    # The LiveView asks the daemon from its own process.
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Settings.reset_cache()
    Config.reset_inferred_orchestrator()
    Settings.set("setup_completed", "false")

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, original)
      Application.put_env(:homelab, :docker_client, original_client)
      Config.reset_inferred_orchestrator()
      Settings.reset_cache()
    end)

    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  defp daemon(swarm) do
    stub(Homelab.Mocks.DockerClient, :get, fn "/info", _opts ->
      {:ok, %{"ServerVersion" => "27.3.1", "Swarm" => swarm}}
    end)
  end

  test "with nothing recorded, a Swarm manager starts on Docker Swarm", %{conn: conn} do
    daemon(%{"LocalNodeState" => "active", "ControlAvailable" => true})

    {:ok, view, _html} = live(conn, ~p"/setup?step=3")

    assert has_element?(view, "#orchestrator-docker_swarm-selected")
    refute has_element?(view, "#orchestrator-docker_engine-selected")
    refute has_element?(view, "#setup-orchestrator-unknown")
  end

  test "the recorded orchestrator is the one it starts on", %{conn: conn} do
    daemon(%{"LocalNodeState" => "inactive", "ControlAvailable" => false})
    Settings.set("orchestrator", "docker_swarm")

    {:ok, view, _html} = live(conn, ~p"/setup?step=3")

    assert has_element?(view, "#orchestrator-docker_swarm-selected")
    refute has_element?(view, "#orchestrator-docker_engine-selected")
  end

  test "a daemon that cannot be asked selects nothing and says why", %{conn: conn} do
    stub(Homelab.Mocks.DockerClient, :get, fn "/info", _opts ->
      {:error, {:connection_error, :econnrefused}}
    end)

    {:ok, view, _html} = live(conn, ~p"/setup?step=3")

    refute has_element?(view, "#setup-orchestrators .hl-pill")

    assert has_element?(
             view,
             "#setup-orchestrator-unknown.hl-notice.hl-error strong",
             "Could not tell which orchestrator this host runs"
           )

    assert has_element?(view, "#setup-orchestrator-unknown code", ":econnrefused")

    html = view |> element("#setup-next") |> render_click()
    assert html =~ "Please select an orchestrator."
    assert Settings.get("orchestrator") == nil
  end
end
