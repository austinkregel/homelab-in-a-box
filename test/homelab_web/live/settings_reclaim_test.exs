defmodule HomelabWeb.SettingsReclaimTest do
  # Reclaim on Settings → Import, when the re-deploy it would plan cannot be planned.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.Releases

  setup :set_mox_global
  setup :verify_on_exit!

  @service_id "svc0123456789abcdef"

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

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

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts ->
        {:ok, [%{"ID" => @service_id, "Spec" => %{"Name" => "homelab_plex"}}]}

      "/containers/json?all=true&filters=" <> _, _opts ->
        {:ok, [%{"Id" => "task1"}]}
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> _id, _opts ->
      flunk("the swarm service must not be removed when the re-deploy would be refused")
    end)

    :ok
  end

  test "a re-deploy that would be refused leaves the service running and says why",
       %{conn: conn} do
    deployment =
      insert(:deployment,
        tenant: insert(:tenant),
        app_template: insert(:app_template, name: "Plex", required_env: ["PLEX_CLAIM"]),
        external_id: @service_id
      )

    {:ok, view, _html} = live(conn, ~p"/settings?section=import")
    view |> element("#import-reclaim-#{deployment.id}") |> render_click()

    assert has_element?(view, "#flash-error", "PLEX_CLAIM")
    assert has_element?(view, "#flash-error", "Nothing was removed")

    # Still stranded, so it is still offered.
    assert has_element?(view, "#import-reclaim-#{deployment.id}")
    assert Deployments.get_deployment!(deployment.id).external_id == @service_id
    assert Releases.driving_release(deployment.id) == nil
  end
end
