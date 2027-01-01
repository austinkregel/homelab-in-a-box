defmodule HomelabWeb.SettingsAppNetworksTest do
  @moduledoc """
  The App networks group of Settings › Infrastructure: apps still to move onto a network
  of their own and what each waits for, the one moving, the ones that failed with the reason, and asking for the
  failed ones again.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Deployments
  alias Homelab.Deployments.{Releases, RouteNetwork}
  alias Homelab.Docker.{HostRoutesStub, KnownRoutes, Network, PlainEngineClient}
  alias Homelab.Infrastructure.TraefikAccessStub
  alias Homelab.Mocks.{DockerClient, Orchestrator}
  alias Homelab.Repo
  alias Homelab.Settings
  alias Homelab.StackDaemon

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

  # What there is: a workload per `{deployment, network}`, whose label names the network. It
  # runs, unless a third element says it has no health to report: then it has exited.
  defp on_networks(workloads) do
    services =
      for workload <- workloads do
        {deployment, network, health} =
          if tuple_size(workload) == 2, do: Tuple.insert_at(workload, 2, :none), else: workload

        %{
          id: deployment.external_id,
          name: "app-#{deployment.id}",
          state: if(health, do: :running, else: :failed),
          health: health || :none,
          labels: %{"homelab.managed" => "true", "traefik.docker.network" => network}
        }
      end

    stub(Orchestrator, :list_services, fn -> {:ok, services} end)
  end

  defp app(tenant, slug, attrs \\ []) do
    template = insert(:app_template, slug: slug, name: slug, exposure_mode: :public)

    insert(
      :deployment,
      Keyword.merge(
        [
          tenant: tenant,
          app_template: template,
          domain: "#{slug}.example.com",
          external_id: "c-#{slug}",
          status: :running
        ],
        attrs
      )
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
    message = "Docker has no addresses left. See #{Network.address_pools_doc()}"
    move = moved(first, :rolled_back, message)

    move.steps
    |> Enum.find(&(&1.type == :ensure_route_network))
    |> Ecto.Changeset.change(status: :failed, resource_handle: %{"failure" => "docker"})
    |> Repo.update!()

    on_networks([{first, "homelab-iab-internal"}, {second, "homelab-iab-internal"}])
    view = open(ctx.conn)

    assert has_element?(view, "#app-networks-blocked", Network.address_pools_doc())
    assert has_element?(view, reason(first), Network.address_pools_doc())
    assert has_element?(view, "#app-networks-failed #app-networks-retry", "Move again")
  end

  # No move has failed, and the routes of the host are read again when someone asks.
  test "can look again for addresses while there are none", %{conn: conn, tenant: tenant} do
    for key <- [:host_routes_ms, :host_routes_again_ms], do: StackDaemon.put_env(key, 60_000)
    KnownRoutes.forget()
    on_exit(&KnownRoutes.forget/0)
    HostRoutesStub.stage("10.192.0.0/10 via 192.168.1.2 dev eth0")
    app = app(tenant, "blog")
    on_networks([{app, "homelab-iab-internal"}])
    view = open(conn)

    assert has_element?(view, "#app-networks-blocked", "10.192.0.0/10 via")
    assert has_element?(view, state(app), "Waiting")
    HostRoutesStub.stage("")

    view |> element("#app-networks-stopped #app-networks-retry", "Look again") |> render_click()

    assert has_element?(view, "#flash-info", "HIAB is looking again")
    refute has_element?(view, "#app-networks-blocked")
    refute has_element?(view, "#app-networks-retry")
  end

  test "shows that the moves go on once another range is saved", %{conn: conn, tenant: tenant} do
    on_exit(fn -> Settings.evict("network_range") end)
    for key <- [:host_routes_ms, :host_routes_again_ms], do: StackDaemon.put_env(key, 60_000)
    KnownRoutes.forget()
    on_exit(&KnownRoutes.forget/0)
    HostRoutesStub.stage("10.192.0.0/10 via 192.168.1.2 dev eth0")
    app = app(tenant, "blog")
    on_networks([{app, "homelab-iab-internal"}])
    view = open(conn)
    assert has_element?(view, "#app-networks-blocked", "10.192.0.0/10 via")

    view
    |> form("#settings-form", %{"network_addresses" => %{"range" => "172.29.0.0/16"}})
    |> render_submit()

    assert has_element?(view, "#flash-info", "new range")
    refute has_element?(view, "#app-networks-blocked")
    assert has_element?(view, reason(app), "It moves by itself when its turn comes.")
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

  for {state, status, health, says} <- [
        {"Down", :failed, nil, "Press Start"},
        {"Down", :stopped, nil, "Press Start"},
        {"Crashed", :failed, :healthy, "Press Start"},
        {"Unhealthy", :deploying, :unhealthy, "once it is healthy"},
        {"Starting", :deploying, :none, "once it is"}
      ] do
    test "shows one that is #{status} (#{inspect(health)}) as #{state}, and what helps", ctx do
      app = app(ctx.tenant, "wiki", status: unquote(status))
      on_networks([{app, "homelab-iab-internal", unquote(health)}])
      view = open(ctx.conn)

      assert has_element?(view, state(app), unquote(state))
      assert has_element?(view, reason(app), unquote(says))
      refute has_element?(view, reason(app), "when its turn comes")
    end
  end

  for {state, status, release, says} <- [
        {"Deploying", :deploying, :provisioning, "that moves it too"},
        {"Deploy failed", :failed, :rolled_back, "Its last deploy failed."}
      ] do
    test "shows one whose newest release is #{release} as #{state}", ctx do
      app = app(ctx.tenant, "wiki", status: unquote(status))
      on_networks([{app, "homelab-iab-internal", :healthy}])
      {:ok, release} = Deployments.reconverge_release(Deployments.get_deployment!(app.id))
      release |> Ecto.Changeset.change(status: unquote(release)) |> Repo.update!()
      view = open(ctx.conn)

      assert has_element?(view, state(app), unquote(state))
      assert has_element?(view, reason(app), unquote(says))
    end
  end

  test "says of an app that is to be moved that it moves by itself", ctx do
    app = app(ctx.tenant, "wiki")
    on_networks([{app, "homelab-iab-internal"}])
    assert has_element?(open(ctx.conn), reason(app), "It moves by itself when its turn comes.")
  end

  test "shows two apps that one keeps from moving, each with the other and its space", ctx do
    web = app(ctx.tenant, "web")
    home = insert(:tenant, name: "Home", slug: "home")
    checker = app(home, "checker", command_override: ["check", "http://homelab_media_web"])
    on_networks([{web, "homelab-iab-internal"}, {checker, "homelab-iab-internal"}])
    ids = [web.external_id, checker.external_id]

    StackDaemon.put_env(:docker_client, DockerClient)

    stub(DockerClient, :get, fn path, opts ->
      case path do
        "/containers/json?" <> _ -> {:ok, for(id <- ids, do: on_shared(id))}
        "/containers/c-" <> _ -> {:ok, %{}}
        _other -> PlainEngineClient.get(path, opts)
      end
    end)

    view = open(ctx.conn)

    for {app, other} <- [{web, "checker in Home"}, {checker, "web in Media"}] do
      assert has_element?(view, state(app), "Not moved")
      assert has_element?(view, reason(app), other)
      assert has_element?(view, reason(app), "Use the public address")
    end
  end

  defp on_shared(id) do
    %{
      "Id" => id,
      "Names" => ["/#{id}"],
      "State" => "running",
      "Labels" => %{"homelab.managed" => "true"},
      "NetworkSettings" => %{"Networks" => %{"homelab-iab-internal" => %{}}}
    }
  end

  test "asking again leaves a failed app that is down as down, with its reason", ctx do
    app = app(ctx.tenant, "wiki", status: :failed)
    moved(app, :rolled_back, "Traefik gets no answer from wiki.example.com (502).")
    on_networks([{app, "homelab-iab-internal", nil}])
    view = open(ctx.conn)
    assert has_element?(view, state(app), "Failed")

    view |> element("#app-networks-retry") |> render_click()

    assert has_element?(view, "#flash-info", "The running apps that still have to move")
    assert has_element?(view, state(app), "Down")
    assert has_element?(view, reason(app), "Press Start")
    assert has_element?(view, reason(app), "no answer from wiki.example.com (502)")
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

  # A move tells of each of its steps, and reading where the apps stand asks Docker about
  # every one of them.
  test "reads where the apps stand once for what a release tells in quick succession", ctx do
    app = app(ctx.tenant, "gitea")
    view = open(ctx.conn)
    test_pid = self()

    stub(Orchestrator, :list_services, fn ->
      send(test_pid, :read)
      {:ok, []}
    end)

    updated = {:release_updated, app.id}
    for _step <- 1..12, do: send(view.pid, updated)
    render(view)
    assert_received :read
    refute_received :read

    # When the wait is over, what came during it is read, and then nothing more.
    for _once_more <- 1..2, do: send(view.pid, :route_move_refreshed)
    render(view)
    assert_received :read
    refute_received :read

    send(view.pid, updated)
    render(view)
    assert_received :read
  end

  test "an orchestrator that does not answer is said, not shown as nothing to move", ctx do
    stub(Orchestrator, :list_services, fn -> {:error, :econnrefused} end)

    assert has_element?(open(ctx.conn), "#app-networks-error", "econnrefused")
  end
end
