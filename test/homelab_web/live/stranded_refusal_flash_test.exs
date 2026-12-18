defmodule HomelabWeb.StrandedRefusalFlashTest do
  # A deployment still running as a Docker Swarm service, on its own page and on
  # Settings › Import: what the operator is told when a release for it is refused, and what
  # Settings lists once a Reclaim removed the service but its task containers stayed.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{Reclaim, Releases}

  setup :set_mox_global
  setup :verify_on_exit!

  @service_id "g80c1na7x6snxs3j1p5qeqdr2"
  @unreachable {:error, {:connection_error, :docker_unavailable}}

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:error, :not_found} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    prev_client = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

    on_exit(fn ->
      if prev_client,
        do: Application.put_env(:homelab, :docker_client, prev_client),
        else: Application.delete_env(:homelab, :docker_client)
    end)

    # The Swarm service and its task container are running; the rest of the daemon does
    # not answer.
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts ->
        {:ok, [%{"ID" => @service_id, "Spec" => %{"Name" => "homelab_home_redis"}}]}

      "/containers/json?all=true&filters=" <> _rest, _opts ->
        {:ok, [%{"Id" => "15135c2e831a"}]}

      _path, _opts ->
        @unreachable
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn _path, _body, _opts -> @unreachable end)

    stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
      flunk("nothing is removed for a refused release (#{path})")
    end)

    deployment =
      insert(:deployment,
        tenant: insert(:tenant, slug: "home"),
        app_template: insert(:app_template, slug: "redis", name: "Redis"),
        external_id: @service_id,
        status: :stopped
      )

    %{deployment: deployment}
  end

  defp refusal(deployment),
    do: Reclaim.refusal_message({:stranded_on_swarm, deployment.id, @service_id})

  test "Start says it still runs as a Swarm service and sends the operator to Reclaim",
       %{conn: conn, deployment: deployment} do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}")

    render_click(view, "start", %{})
    render_async(view)

    assert has_element?(view, "#flash-error", "Settings › Import")
    assert has_element?(view, "#flash-error", refusal(deployment))
    assert Releases.get_active_release(deployment.id) == nil
  end

  test "Redeploy says it still runs as a Swarm service and sends the operator to Reclaim",
       %{conn: conn, deployment: deployment} do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}")

    render_click(view, "redeploy")

    assert has_element?(view, "#flash-error", "Could not start a new release")
    assert has_element?(view, "#flash-error", refusal(deployment))
    assert Releases.get_active_release(deployment.id) == nil
  end

  test "a config save is kept and says why it was not applied",
       %{conn: conn, deployment: deployment} do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}")
    render_click(view, "switch_tab", %{"tab" => "settings"})
    render_click(view, "start_settings_edit")
    render_submit(view, "save_settings", %{"settings" => %{"memory_mb" => "1024"}})

    assert has_element?(view, "#flash-error", "Saved, but not applied")
    assert has_element?(view, "#flash-error", refusal(deployment))

    assert Deployments.get_deployment!(deployment.id).resource_limits_override["memory_mb"] ==
             1024

    assert Releases.get_active_release(deployment.id) == nil
  end

  test "Settings lists a deployment whose service was removed while its tasks still run",
       %{conn: conn, deployment: deployment} do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts -> {:ok, []}
      "/containers/json?all=true&filters=" <> _rest, _opts -> {:ok, [%{"Id" => "15135c2e831a"}]}
      _path, _opts -> @unreachable
    end)

    {:ok, view, _html} = live(conn, ~p"/settings?section=import")

    row = "#import-stranded #import-stranded-#{deployment.id}"
    assert has_element?(view, row, "Swarm service removed")
    assert has_element?(view, row, "1 task container(s)")
    assert has_element?(view, "#import-reclaim-#{deployment.id}")
  end

  test "Settings says so when Docker cannot be asked, rather than listing nothing",
       %{conn: conn} do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts -> {:ok, []}
      "/containers/json?all=true&filters=" <> _rest, _opts -> {:error, :timeout}
      _path, _opts -> @unreachable
    end)

    {:ok, view, _html} = live(conn, ~p"/settings?section=import")

    assert has_element?(view, "#import-stranded-error-notice", ":timeout")
    refute has_element?(view, "#import-stranded")
  end
end
