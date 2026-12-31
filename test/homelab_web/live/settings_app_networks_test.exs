defmodule HomelabWeb.SettingsAppNetworksTest do
  @moduledoc """
  The App networks group of Settings › Infrastructure: apps still to move onto a network
  of their own, the one moving, the ones that failed with the reason, and asking for the
  failed ones again.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Deployments
  alias Homelab.Deployments.{Releases, RouteNetwork}
  alias Homelab.Docker.Network
  alias Homelab.Infrastructure.TraefikAccessStub
  alias Homelab.Mocks.Orchestrator
  alias Homelab.Repo
  alias Homelab.Settings

  setup :set_mox_global

  setup do
    TraefikAccessStub.stage(%{ready: fn -> :ok end})
    on_exit(fn -> Settings.evict("route_move_retried_release") end)

    for {name, value} <- [
          driver_id: "docker_engine",
          display_name: "Docker Engine",
          description: "Standalone containers"
        ],
        do: stub(Orchestrator, name, fn -> value end)

    stub(Homelab.Mocks.Gateway, :driver_id, fn -> "traefik" end)
    stub(Homelab.Mocks.Gateway, :display_name, fn -> "Traefik" end)
    stub(Homelab.Mocks.Gateway, :description, fn -> "Traefik reverse proxy" end)
    on_networks([])

    %{tenant: insert(:tenant, name: "Media", slug: "media")}
  end

  # What runs: a workload per `{deployment, network}`, whose label names the network.
  defp on_networks(workloads) do
    services =
      for {deployment, network} <- workloads do
        %{
          id: deployment.external_id,
          name: "app-#{deployment.id}",
          state: :running,
          labels: %{"homelab.managed" => "true", "traefik.docker.network" => network}
        }
      end

    stub(Orchestrator, :list_services, fn -> {:ok, services} end)
  end

  defp app(tenant, slug) do
    template = insert(:app_template, slug: slug, name: slug, exposure_mode: :public)

    insert(:deployment,
      tenant: tenant,
      app_template: template,
      domain: "#{slug}.example.com",
      external_id: "c-#{slug}",
      status: :running
    )
  end

  defp moved(deployment, status, reason \\ nil) do
    {:ok, release} = Deployments.plan_route_move(Deployments.get_deployment!(deployment.id))

    release
    |> Ecto.Changeset.change(status: status, error_message: reason)
    |> Repo.update!()
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=infrastructure")
    view
  end

  defp state(app), do: "#app-network-#{app.id}-state"
  defp reason(app), do: "#app-network-#{app.id}-reason"

  test "an install with nothing to move shows no group", %{conn: conn, tenant: tenant} do
    app = app(tenant, "gitea")
    on_networks([{app, RouteNetwork.name(app)}])

    refute has_element?(open(conn), "#infra-app-networks")
  end

  test "lists each app with where its move stands", %{conn: conn, tenant: tenant} do
    [waiting, moving, failed, done] =
      for slug <- ~w(blog gitea wiki photos), do: app(tenant, slug)

    moved(moving, :provisioning)
    moved(failed, :rolled_back, "Traefik gets no answer from wiki.example.com (502).")
    moved(done, :running)

    on_networks([
      {waiting, "homelab-iab-internal"},
      {moving, "homelab-iab-internal"},
      {failed, "homelab-iab-internal"},
      {done, RouteNetwork.name(done)}
    ])

    view = open(conn)

    assert has_element?(view, state(waiting), "Waiting")
    assert has_element?(view, state(moving), "Moving")
    assert has_element?(view, state(failed), "Failed")
    assert has_element?(view, reason(failed), "no answer from wiki.example.com (502)")
    assert has_element?(view, state(done), "Moved")
    refute has_element?(view, "#app-networks-blocked")

    assert has_element?(
             view,
             "#app-network-#{failed.id}-link[href='/deployments/#{failed.id}?tab=releases']"
           )
  end

  test "says why nothing is moved while Traefik does not run", %{conn: conn, tenant: tenant} do
    TraefikAccessStub.stage(%{})
    app = app(tenant, "gitea")
    on_networks([{app, "homelab-iab-internal"}])

    assert has_element?(open(conn), "#app-networks-blocked", "homelab-traefik")
  end

  test "names the page on address pools once Docker has none left", ctx do
    [first, second] = for slug <- ~w(blog gitea), do: app(ctx.tenant, slug)
    moved(first, :rolled_back, "Docker has no addresses left. See #{Network.address_pools_doc()}")
    on_networks([{first, "homelab-iab-internal"}, {second, "homelab-iab-internal"}])
    view = open(ctx.conn)

    assert has_element?(view, "#app-networks-blocked", Network.address_pools_doc())
    assert has_element?(view, reason(first), Network.address_pools_doc())
  end

  test "asking again puts the failed apps back in line", %{conn: conn, tenant: tenant} do
    app = app(tenant, "wiki")
    moved(app, :rolled_back, "Traefik gets no answer from wiki.example.com (502).")
    on_networks([{app, "homelab-iab-internal"}])
    view = open(conn)

    view |> element("#app-networks-retry") |> render_click()

    assert has_element?(view, state(app), "Waiting")
    refute has_element?(view, "#app-networks-retry")
  end

  test "follows a move while the page is open", %{conn: conn, tenant: tenant} do
    app = app(tenant, "gitea")
    on_networks([{app, "homelab-iab-internal"}])
    view = open(conn)
    assert has_element?(view, state(app), "Waiting")

    moved(app, :provisioning)
    Phoenix.PubSub.broadcast(Homelab.PubSub, Releases.topic(), {:release_updated, app.id})

    assert has_element?(view, state(app), "Moving")
  end

  test "an orchestrator that does not answer is said, not shown as nothing to move", ctx do
    stub(Orchestrator, :list_services, fn -> {:error, :econnrefused} end)

    assert has_element?(open(ctx.conn), "#app-networks-error", "econnrefused")
  end
end
