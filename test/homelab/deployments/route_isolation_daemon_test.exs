defmodule Homelab.Deployments.RouteIsolationDaemonTest do
  @moduledoc """
  What an app can connect to, tried from inside its container, on a daemon outside a swarm
  and on a Swarm manager (`:integration`; see `Homelab.SwarmTestDaemon`), and moving an app
  that was deployed before route networks onto its own.

  Real releases create the apps, with the driver of each daemon, behind a real Traefik. Each
  app answers HTTP on port 8000. A container that listens on 5432 under the name of HIAB's
  database, on HIAB's network, stands in for it.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 600_000

  import Homelab.Factory
  import Homelab.LiveApp
  import Homelab.LiveStack, only: [eventually: 2, run!: 1, start_container!: 2]
  import Mox, only: [set_mox_global: 1]

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases, RouteMove, RouteNetwork, SpecBuilder}
  alias Homelab.Docker.{Client, Network, ReqClient}
  alias Homelab.{LiveTraefik, StackDaemon, SwarmTestDaemon}
  alias Homelab.Orchestrators.{DockerEngine, DockerSwarm}

  @image "python:3-alpine"
  @port 8000
  @database "homelab-iab-postgres"

  setup :set_mox_global

  setup %{daemon: daemon} do
    case daemon do
      :plain -> SwarmTestDaemon.use_plain!(global: true)
      :swarm -> SwarmTestDaemon.use!(global: true)
    end

    orchestrator = if daemon == :swarm, do: DockerSwarm, else: DockerEngine

    for {key, value} <- [
          orchestrator: orchestrator,
          traefik_access: LiveTraefik,
          route_move_timeout_ms: 60_000,
          route_record_within_ms: 15_000,
          verify_route_interval_ms: 1_000
        ],
        do: StackDaemon.put_env(key, value)

    without_ingress_or_dns!()
    url = ReqClient.base_url()
    on_exit(fn -> clean_up(url) end)

    SwarmTestDaemon.pull!(@image)
    start_traefik!()
    LiveTraefik.start_asker!()

    start_container!(@database, %{
      "Image" => @image,
      "Cmd" => ["python", "-m", "http.server", "5432"],
      "HostConfig" => %{"NetworkMode" => ingress()}
    })

    assert eventually(fn -> LiveTraefik.ready() end, &(&1 == :ok))
    :ok
  end

  for daemon <- [:plain, :swarm] do
    describe "on a daemon in #{daemon} mode" do
      @describetag daemon: daemon

      test "an app reaches its own space and nothing else, and Traefik reaches it" do
        [one, two] = for space <- ~w(isolationone isolationtwo), do: app!(space)
        for app <- [one, two], do: run!(planned_release(app))

        for app <- [one, two],
            do: assert(eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200})))

        neighbour = beside!("isolationone")
        stranger = beside!("isolationthree")
        [first, second] = Enum.map([one, two], &container!/1)
        database = addresses(@database)

        # What refuses below is reached from where it may be.
        assert LiveTraefik.connect("hiabtest-asker", @database, 5432) == "open"
        for ip <- database, do: assert(LiveTraefik.connect("hiabtest-asker", ip, 5432) == "open")

        name = SpecBuilder.service_name(one.tenant, one.app_template)
        assert LiveTraefik.connect(neighbour, name, @port) == "open"

        for {from, app} <- [{second, first}, {first, second}, {stranger, first}],
            ip <- addresses(app) ++ gateway_addresses(app) do
          assert {^ip, "closed" <> _} = {ip, LiveTraefik.connect(from, ip, @port)}
        end

        assert "closed" <> _ = LiveTraefik.connect(second, name, @port)
        assert "closed" <> _ = LiveTraefik.connect(stranger, name, @port)

        for from <- [first, second, neighbour],
            host <- [@database | database] ++ gateway_addresses(@database) do
          assert {^host, "closed" <> _} = {host, LiveTraefik.connect(from, host, 5432)}
        end
      end

      test "an app from before route networks moves, and is cut off from the database" do
        app = app!("isolationmove")
        old = deployed_before!(app)
        assert LiveTraefik.connect(container!(app), @database, 5432) == "open"
        assert {:ok, %{waiting: [%{deployment: %{id: id}}]}} = RouteMove.status()
        assert id == app.id

        run!(planned_move(app))

        assert LiveTraefik.status(app.domain) == {:ok, 200}
        moved = container!(app)
        refute moved == old
        assert RouteNetwork.name(app) in container_networks(moved)
        refute ingress() in container_networks(moved)
        assert "closed" <> _ = LiveTraefik.connect(moved, @database, 5432)

        for ip <- addresses(@database),
            do: assert("closed" <> _ = LiveTraefik.connect(moved, ip, 5432))

        assert {:ok, %{waiting: [], moved: [_]}} = RouteMove.status()
      end

      # The port in the app's settings was changed and never deployed: nothing listens there.
      test "a move whose route does not answer puts the app back, still answering" do
        app = app!("isolationback")
        old = deployed_before!(app)
        {:ok, _} = Deployments.update_deployment(reload(app), %{routed_port: 9})

        assert {:cancel, {:rolled_back, _}} =
                 ReleaseRunner.run(planned_move(app).id, owner: "t")

        assert {:ok, %{failed: [%{reason: reason}]}} = RouteMove.status()
        assert reason =~ app.domain

        assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
        back = container!(app)
        assert ingress() in container_networks(back)
        refute RouteNetwork.name(app) in container_networks(back)
        if unquote(daemon) == :plain, do: assert(back == old)
      end

      test "HIAB killed while a move waits for its route finishes the move when it is back" do
        app = app!("isolationkill")
        deployed_before!(app)
        release = planned_move(app)

        StackDaemon.put_env(LiveTraefik, asked: fn -> Process.exit(self(), :kill) end)
        {pid, ref} = spawn_monitor(fn -> ReleaseRunner.run(release.id, owner: "dead") end)
        assert_receive {:DOWN, ^ref, :process, ^pid, _killed}, 120_000
        Application.put_env(:homelab, LiveTraefik, [])

        Repo.update_all(Homelab.Deployments.Release,
          set: [lease_expires_at: ~U[2020-01-01 00:00:00Z]]
        )

        assert [%{id: id}] = Releases.list_resumable_releases()
        assert id == release.id
        run!(release)

        assert LiveTraefik.status(app.domain) == {:ok, 200}
        assert [_only] = containers(app)
        assert RouteNetwork.name(app) in container_networks(container!(app))
        refute ingress() in container_networks(container!(app))
      end
    end
  end

  # -- apps --

  defp app!(space) do
    tenant = insert(:tenant, name: space, slug: space)

    template =
      insert(:app_template,
        slug: "web-#{space}",
        image: @image,
        exposure_mode: :public,
        required_env: [],
        default_env: %{},
        volumes: [],
        command: ["python", "-m", "http.server", to_string(@port)],
        ports: [%{"internal" => to_string(@port), "role" => "web"}],
        health_check: %{},
        resource_limits: %{}
      )

    :deployment
    |> insert(
      tenant: tenant,
      app_template: template,
      domain: "#{space}.example.test",
      status: :pending
    )
    |> reload()
  end

  defp reload(app), do: Deployments.get_deployment!(app.id)

  defp planned_release(app) do
    assert {:ok, release} = Deployments.deploy_release(reload(app))
    release
  end

  # The app as a release before route networks left it: on the network it shares with HIAB,
  # which its Traefik label names. Returns its container.
  defp deployed_before!(app) do
    assert {:ok, spec} = SpecBuilder.build(Deployments.with_associations(reload(app)))
    own = RouteNetwork.name(app)

    labels =
      Map.new(spec.labels, fn {key, value} ->
        {key, if(value == own, do: ingress(), else: value)}
      end)

    spec = %{spec | labels: labels, routing_networks: [ingress()]}

    assert {:ok, id} = Homelab.Config.orchestrator().deploy(spec)
    {:ok, _} = Deployments.update_deployment(reload(app), %{external_id: id, status: :running})
    assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
    container!(app)
  end

  defp planned_move(app) do
    {:ok, services} = Homelab.Config.orchestrator().list_services()
    RouteMove.advance(Map.new(services, &{&1.id, &1}), MapSet.new())
    assert release = Releases.get_active_release(app.id)
    release
  end

  # A container of the space that HIAB did not create.
  defp beside!(space) do
    network = SpecBuilder.tenant_network(%{slug: space})
    assert :ok = Network.ensure(network)

    start_container!("hiabtest-#{space}", %{
      "Image" => @image,
      "Cmd" => ["sleep", "100000"],
      "HostConfig" => %{"NetworkMode" => network}
    })
  end

  # -- containers --

  # The app's running containers: its own, or those of its service's tasks.
  defp containers(app) do
    filters =
      URI.encode(Jason.encode!(%{"label" => ["homelab.deployment_id=#{app.id}"]}))

    assert {:ok, containers} = Client.get("/containers/json?filters=#{filters}")

    if containers == [] do
      named("/containers/json?", SpecBuilder.service_name(app.tenant, app.app_template))
    else
      containers
    end
  end

  defp container!(app) do
    assert eventually(fn -> containers(app) end, &match?([_], &1))
    assert [%{"Id" => id}] = containers(app)
    id
  end

  defp endpoints(container) do
    assert {:ok, %{"NetworkSettings" => %{"Networks" => networks}}} =
             Client.get("/containers/#{container}/json")

    networks
  end

  defp container_networks(container), do: Map.keys(endpoints(container))

  defp addresses(container) do
    for {_network, %{"IPAddress" => ip}} <- endpoints(container), ip not in [nil, ""], do: ip
  end

  # On a Swarm manager a container on an overlay is on `docker_gwbridge` as well, for its way
  # out, which every such container shares. Docker does not list it among its networks.
  defp gateway_addresses(container) do
    assert {:ok, %{"Id" => id}} = Client.get("/containers/#{container}/json")

    case Client.get("/networks/docker_gwbridge") do
      {:ok, %{"Containers" => %{^id => %{"IPv4Address" => address}}}} ->
        [address |> String.split("/") |> hd()]

      {:error, {:not_found, _body}} ->
        []
    end
  end

  # Straight to the daemon: the client's configuration is put back by the time this runs.
  defp clean_up(url) do
    for {path, key} <- [{"services", "ID"}, {"containers", "Id"}],
        %{^key => id} <- list(url, path, "homelab_isolation"),
        do: delete!("#{url}/#{path}/#{id}?force=true&v=true")

    for name <-
          ~w(homelab-traefik hiabtest-asker hiabtest-isolationone hiabtest-isolationthree) ++
            [@database],
        do: delete!("#{url}/containers/#{name}?force=true&v=true")

    for prefix <- ["homelab_tenant_isolation", RouteNetwork.prefix()],
        %{"Name" => name} <- list(url, "networks", prefix),
        do: remove_network!("#{url}/networks/#{name}", 30)
  end

  defp list(url, path, name) do
    filters = Jason.encode!(%{"name" => [name]})
    path = if path == "containers", do: "containers/json", else: path

    case Req.get!("#{url}/#{path}", params: [all: true, filters: filters], retry: false) do
      %{status: 200, body: found} -> found
      # A daemon outside a swarm has no services.
      %{status: 503} -> []
    end
  end

  defp delete!(url) do
    assert {:ok, %{status: status}} = Req.delete(url, retry: false)
    assert status in [200, 204, 404]
  end

  # A service's tasks let go of its networks a moment after the service is gone.
  defp remove_network!(url, tries) do
    case Req.delete(url, retry: false) do
      {:ok, %{status: status}} when status in [204, 404] -> :ok
      {:ok, _in_use} when tries > 0 -> Process.sleep(1_000) && remove_network!(url, tries - 1)
      other -> flunk("#{url} was not removed: #{inspect(other)}")
    end
  end
end
