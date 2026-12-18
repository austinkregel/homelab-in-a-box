defmodule HomelabWeb.OrchestratorChoiceTest do
  @moduledoc """
  The two pages that record an orchestrator, Settings › Infrastructure and the setup
  wizard's third step, record only an id that names a driver. The Settings page shows an
  orchestrator it cannot resolve as an error beside the choices, so the operator can pick
  one, instead of failing to render.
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

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, original)
      Application.put_env(:homelab, :docker_client, original_client)
      Config.reset_inferred_orchestrator()
      Settings.reset_cache()
    end)

    :ok
  end

  defp daemon(:inactive) do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _ ->
        {:ok, %{"ServerVersion" => "27.3.1", "Swarm" => %{"LocalNodeState" => "inactive"}}}

      "/version", _ ->
        {:ok, %{"Version" => "27.3.1"}}

      _, _ ->
        {:error, {:not_found, %{}}}
    end)
  end

  defp daemon(:unreachable) do
    stub(Homelab.Mocks.DockerClient, :get, fn _path, _ ->
      {:error, {:connection_error, :econnrefused}}
    end)
  end

  defp open_settings(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=infrastructure")
    view
  end

  describe "Settings › Infrastructure" do
    test "refuses an orchestrator id that names no driver, listing the ids there are",
         %{conn: conn} do
      daemon(:inactive)
      {:ok, _} = Settings.set("orchestrator", "docker_engine")
      view = open_settings(conn)

      render_click(view, "save_orchestrator", %{"driver" => "docker"})

      assert has_element?(view, "#flash-error", ~s("docker"))
      assert has_element?(view, "#flash-error", "docker_engine, docker_swarm")
      refute has_element?(view, "#flash-info")
      assert Settings.get("orchestrator") == "docker_engine"
      assert has_element?(view, "#orchestrator-docker_engine[aria-pressed='true']")
    end

    test "a recorded id that names no driver is an error beside the choices, none pressed",
         %{conn: conn} do
      daemon(:inactive)
      {:ok, _} = Settings.set("orchestrator", "docker")
      view = open_settings(conn)

      assert has_element?(view, "#infra-orchestrator-error.hl-notice.hl-error")
      assert has_element?(view, "#infra-orchestrator-error", ~s("docker"))
      assert has_element?(view, "#infra-orchestrator-error", "docker_engine, docker_swarm")
      refute has_element?(view, "#orchestrator-choices [aria-pressed='true']")

      view |> element("#orchestrator-docker_swarm") |> render_click()

      assert Settings.get("orchestrator") == "docker_swarm"
      refute has_element?(view, "#infra-orchestrator-error")
      assert has_element?(view, "#orchestrator-docker_swarm[aria-pressed='true']")
    end

    test "with nothing recorded and a daemon that cannot be asked, it says why",
         %{conn: conn} do
      daemon(:unreachable)
      view = open_settings(conn)

      assert has_element?(view, "#infra-orchestrator-error.hl-notice.hl-error")
      assert has_element?(view, "#infra-orchestrator-error code", ":econnrefused")
      refute has_element?(view, "#orchestrator-choices [aria-pressed='true']")
    end
  end

  describe "the setup wizard's orchestrator step" do
    setup do
      Settings.set("setup_completed", "false")
      {:ok, conn: Phoenix.ConnTest.build_conn()}
    end

    test "refuses an orchestrator id that names no driver, and stays on the step",
         %{conn: conn} do
      daemon(:inactive)
      {:ok, view, _html} = live(conn, ~p"/setup?step=3")

      render_click(view, "select_orchestrator", %{"driver" => "docker"})
      view |> element("#setup-next") |> render_click()

      assert has_element?(view, "#flash-error", ~s("docker"))
      assert has_element?(view, "#flash-error", "docker_engine, docker_swarm")
      assert Settings.get("orchestrator") == nil
      assert has_element?(view, "#setup-orchestrators")
    end

    test "records an id that names a driver and moves on", %{conn: conn} do
      daemon(:inactive)
      {:ok, view, _html} = live(conn, ~p"/setup?step=3")

      view |> element("#orchestrator-docker_swarm-choose") |> render_click()
      view |> element("#setup-next") |> render_click()

      assert Settings.get("orchestrator") == "docker_swarm"
      assert_patch(view, ~p"/setup?step=4")
    end
  end
end
