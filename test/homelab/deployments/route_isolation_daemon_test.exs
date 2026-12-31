defmodule Homelab.Deployments.RouteIsolationDaemonTest do
  @moduledoc """
  What an app can connect to, tried from inside its container, on a daemon outside a swarm
  and on a Swarm manager (`:integration`; see `Homelab.SwarmTestDaemon`), and moving apps
  that were deployed before route networks off the network they shared.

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
  import Homelab.LiveStack, only: [eventually: 2, eventually: 3, run!: 1, start_container!: 2]
  import Mox, only: [set_mox_global: 1]

  alias Homelab.Deployments

  alias Homelab.Deployments.{
    Release,
    ReleaseRunner,
    Releases,
    RouteMove,
    RouteNetwork,
    SpecBuilder
  }

  alias Homelab.Docker.{Client, Network, ReqClient}
  alias Homelab.{LiveTraefik, StackDaemon, SwarmTestDaemon}
  alias Homelab.Orchestrators.{DockerEngine, DockerSwarm}
  alias Homelab.Services.{DockerEventListener, Reconciler}

  @image "python:3-alpine"
  @port 8000
  @tick_ms 3_000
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

        Repo.update_all(Release, set: [lease_expires_at: ~U[2020-01-01 00:00:00Z]])

        assert [%{id: id}] = Releases.list_resumable_releases()
        assert id == release.id
        run!(release)

        assert LiveTraefik.status(app.domain) == {:ok, 200}
        assert [_only] = containers(app)
        assert RouteNetwork.name(app) in container_networks(container!(app))
        refute ingress() in container_networks(container!(app))
      end

      test "HIAB killed before the new container is made keeps the app for the move" do
        app = app!("isolationstart")
        deployed_before!(app)
        release = planned_move(app)

        kill_at_replace!(release)
        if unquote(daemon) == :plain, do: assert(containers(app) == [])

        moving = {:error, {:moving_to_own_network, app.id}}
        assert Deployments.start_deployment(reload(app)) == moving
        assert Deployments.stop_deployment(reload(app)) == moving
        run!(release)

        assert LiveTraefik.status(app.domain) == {:ok, 200}
        assert [_only] = containers(app)

        assert {:ok, start} = Deployments.start_deployment(reload(app))
        run!(start)
        assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
        assert [_only] = containers(app)
      end

      # Everything that acts on an app by itself runs, as it does in HIAB: the reconciler on
      # its tick, the listener on Docker's events, and a runner for the releases they plan.
      test "several apps move by themselves, and stay reachable" do
        for {key, value} <- [await_health_stable_ms: 10_000, await_health_interval_ms: 1_000],
            do: StackDaemon.put_env(key, value)

        routed = for space <- ~w(isolationa isolationb isolationc), do: app!(space)
        for app <- routed, do: deployed_before!(app)
        db = app!("isolationd", domain: nil, access: :service)
        deployed_before!(db)
        assert LiveTraefik.connect(container!(db), @database, 5432) == "open"
        apps = [db | routed]

        events = record_events!()
        start_supervised!({Task, &run_planned_releases/0})
        start_supervised!(DockerEventListener)
        start_supervised!({Reconciler, interval: @tick_ms})

        ids = Enum.sort(Enum.map(apps, & &1.id))
        assert eventually(fn -> Enum.sort(moved_ids()) end, &(&1 == ids), 300)

        for _pass <- 1..2, do: :ok = Reconciler.sync_now(60_000)
        Process.sleep(3 * @tick_ms)

        # A route that is cut and granted again answers only if no other container started
        # in between, so an answer now does not show that it was never cut.
        for app <- routed do
          assert {app.domain, detached(events, RouteNetwork.name(app))} == {app.domain, []}
          assert {app.domain, LiveTraefik.status(app.domain)} == {app.domain, {:ok, 200}}
          assert RouteNetwork.name(app) in container_networks(container!(app))
        end

        for app <- apps do
          assert {app.domain, reload(app).status} == {app.domain, :running}
          assert {app.domain, started(events, app)} == {app.domain, 1}
          refute ingress() in container_networks(container!(app))
          assert "closed" <> _ = LiveTraefik.connect(container!(app), @database, 5432)
        end

        assert {:ok, %{waiting: [], failed: [], moving: []}} = RouteMove.status()
      end
    end
  end

  # -- HIAB, running --

  # A move whose runner dies with the previous container set aside, as it asks the daemon for
  # the new one. Its lease runs out before anything else looks at the release.
  defp kill_at_replace!(release) do
    Mox.stub_with(Homelab.Mocks.DockerClient, ReqClient)

    Mox.stub(Homelab.Mocks.DockerClient, :post, fn path, body, opts ->
      if path =~ ~r"^/containers/create\?name=homelab_isolation|^/services/[^/]+/update",
        do: Process.exit(self(), :kill),
        else: ReqClient.post(path, body, opts)
    end)

    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    {pid, ref} = spawn_monitor(fn -> ReleaseRunner.run(release.id, owner: "dead") end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 120_000
    Application.put_env(:homelab, :docker_client, ReqClient)

    steps = Releases.get_release(release.id).steps
    assert %{status: :completed} = Enum.find(steps, &(&1.type == :set_aside_stack))
    assert %{status: :running} = Enum.find(steps, &(&1.type == :app_container))

    Repo.update_all(Release, set: [lease_expires_at: ~U[2020-01-01 00:00:00Z]])
  end

  # What the job queue does with the releases the reconciler enqueues.
  defp run_planned_releases do
    for id <- Repo.all(from r in Release, where: r.status == :planning, select: r.id),
        do: ReleaseRunner.run(id, owner: "job-#{id}")

    Process.sleep(200)
    run_planned_releases()
  end

  defp moved_ids do
    {:ok, status} = RouteMove.status()
    assert status.failed == []
    Enum.map(status.moved, & &1.deployment.id)
  end

  # Every container the daemon starts from now on, and every one it takes off a network.
  defp record_events! do
    events = start_supervised!({Agent, fn -> [] end})
    test_pid = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, response} =
           Client.stream_events(%{
             "type" => ["container", "network"],
             "event" => ["start", "disconnect"]
           })

         send(test_pid, :recording)
         record(response, "", events)
       end},
      id: :events
    )

    assert_receive :recording, 10_000
    events
  end

  defp record(response, buffer, events) do
    receive do
      message ->
        {:ok, chunks} = Req.parse_message(response, message)
        data = for {:data, data} <- chunks, into: buffer, do: data
        {lines, [rest]} = data |> String.split("\n") |> Enum.split(-1)
        new = for line <- lines, line != "", do: Jason.decode!(line)
        Agent.update(events, &(&1 ++ new))
        record(response, rest, events)
    end
  end

  defp started(events, app) do
    service = SpecBuilder.service_name(app.tenant, app.app_template)

    starts =
      for %{"Action" => "start", "Actor" => %{"Attributes" => attrs}} <- Agent.get(events, & &1),
          do: attrs

    Enum.count(
      starts,
      &(&1["homelab.deployment_id"] == to_string(app.id) or
          &1["com.docker.swarm.service.name"] == service)
    )
  end

  # The ids of the containers that were taken off `network` once they had started. Swarm
  # can attach a container it is still preparing, detach it and attach it again.
  defp detached(events, network) do
    {_started, detached} =
      events
      |> Agent.get(& &1)
      |> Enum.reduce({MapSet.new(), []}, fn
        %{"Action" => "start", "Actor" => %{"ID" => id}}, {started, detached} ->
          {MapSet.put(started, id), detached}

        %{"Actor" => %{"Attributes" => %{"name" => ^network, "container" => id}}},
        {started, detached} ->
          {started, if(id in started, do: [id | detached], else: detached)}

        _other_network, acc ->
          acc
      end)

    detached
  end

  # -- apps --

  defp app!(space, opts \\ []) do
    tenant = insert(:tenant, name: space, slug: space)

    template =
      insert(:app_template,
        slug: "web-#{space}",
        image: @image,
        exposure_mode: Keyword.get(opts, :access, :public),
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
      domain: Keyword.get(opts, :domain, "#{space}.example.test"),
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
  # which its Traefik label names if it has a route. Returns its container.
  defp deployed_before!(app) do
    assert {:ok, spec} = SpecBuilder.build(Deployments.with_associations(reload(app)))
    own = RouteNetwork.name(app)

    labels =
      Map.new(spec.labels, fn {key, value} ->
        {key, if(value == own, do: ingress(), else: value)}
      end)

    spec =
      if app.domain,
        do: %{spec | labels: labels, routing_networks: [ingress()]},
        else: %{spec | network: ingress()}

    assert {:ok, id} = Homelab.Config.orchestrator().deploy(spec)
    {:ok, _} = Deployments.update_deployment(reload(app), %{external_id: id, status: :running})

    if app.domain,
      do: assert(eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200})))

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

    # HIAB's network too. A Swarm manager is still letting go of it when its last container
    # has gone, and then fails to attach the first container of the next test to it.
    for prefix <- ["homelab_tenant_isolation", RouteNetwork.prefix(), ingress()],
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
