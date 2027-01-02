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

  import Homelab.LiveStack,
    only: [eventually: 2, eventually: 3, remove_network!: 1, run!: 1, start_container!: 2]

  import Mox, only: [set_mox_global: 1]

  alias Homelab.Deployments

  alias Homelab.Deployments.{
    NetworkRange,
    Release,
    ReleaseRunner,
    Releases,
    RouteMove,
    RouteNetwork,
    RouteProbe,
    SpecBuilder
  }

  alias Homelab.{Backups, BackupTarget}
  alias Homelab.Backups.Hold
  alias Homelab.Docker.{Client, HelperContainer, HostRoutes, KnownRoutes, Network, ReqClient}
  alias Homelab.{Infrastructure, LiveTraefik, StackDaemon, SwarmTestDaemon}
  alias Homelab.Networking.Cidr
  alias Homelab.Notifications.Notification
  alias Homelab.Orchestrators.{DockerEngine, DockerSwarm}
  alias Homelab.Services.{DockerEventListener, GatewayProvisioner, Reconciler}
  alias Homelab.{Settings, Tenants}

  @image "python:3-alpine"
  @port 8000
  @tick_ms 3_000
  @database "homelab-iab-postgres"

  setup :set_mox_global

  setup %{daemon: daemon} = context do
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
    start_traefik!([], Map.get(context, :traefik_flags, []))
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

      test "several apps move by themselves, and stay reachable" do
        routed = for space <- ~w(isolationa isolationb isolationc), do: app!(space)
        for app <- routed, do: deployed_before!(app)
        db = app!("isolationd", domain: nil, access: :service)
        deployed_before!(db)
        assert LiveTraefik.connect(container!(db), @database, 5432) == "open"
        apps = [db | routed]

        events = everything_runs!()
        ids = Enum.sort(Enum.map(apps, & &1.id))
        assert eventually(fn -> Enum.sort(moved_ids()) end, &(&1 == ids), 300)

        nothing_more_happens!()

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

  describe "an app that needs one in another space to start" do
    @describetag daemon: :plain

    # Moving either end would take the one that needs the other down: `first` is needed by an
    # app that would move after it, and `last` by one that would move before it.
    test "is left where it is, and so is the other, when its environment says so" do
      first = app!("isolationa")
      after_it = needing!("isolationb", first)
      last = app!("isolationd")
      before_it = needing!("isolationc", last, id: first.id - 1)
      free = app!("isolatione")
      apps = [first, after_it, last, before_it, free]
      old = Map.new(apps, &{&1.id, deployed_before!(&1)})

      events = everything_runs!()
      assert eventually(fn -> moved_ids() end, &(&1 == [free.id]), 120)
      nothing_more_happens!()

      for app <- apps -- [free] do
        assert {app.domain, container!(app), started(events, app)} ==
                 {app.domain, old[app.id], 0}

        assert {app.domain, reload(app).status} == {app.domain, :running}
      end

      for app <- apps,
          do: assert({app.domain, LiveTraefik.status(app.domain)} == {app.domain, {:ok, 200}})

      assert {:ok, %{held: held, waiting: [], moving: [], failed: []}} = RouteMove.status()
      reasons = Map.new(held, &{&1.deployment.id, &1.reason})

      for {one, other} <- [{first, after_it}, {last, before_it}] do
        assert reasons[one.id] =~ "#{other.app_template.name} in #{other.tenant.name}"
        assert reasons[other.id] =~ "#{one.app_template.name} in #{one.tenant.name}"
      end

      # Deploying the one that is needed by hand still moves it.
      run!(planned_release(first))
      refute ingress() in container_networks(container!(first))
    end

    # The one that needs it has lost the shared network, or its container, by then.
    test "keeps the other one from moving while it is down" do
      needed = app!("isolationa")
      needy = needing!("isolationb", needed)
      other = app!("isolationc")
      for app <- [needed, needy, other], do: deployed_before!(app)
      events = everything_runs!()

      held = fn ->
        {:ok, status} = RouteMove.status()
        for entry <- status.held, do: entry.deployment.id
      end

      assert {:ok, _} = Client.post("/containers/#{container!(needy)}/stop?t=0")
      assert eventually(fn -> reload(needy).status end, &(&1 in [:stopped, :failed]), 60)
      assert eventually(fn -> moved_ids() end, &(&1 == [other.id]), 120)
      for _pass <- 1..2, do: :ok = Reconciler.sync_now(60_000)
      assert held.() == [needed.id]

      assert {:ok, _} = Deployments.stop_deployment(reload(needy))
      nothing_more_happens!()

      assert held.() == [needed.id]
      assert {moved_ids(), started(events, needed)} == {[other.id], 0}
      assert ingress() in container_networks(container!(needed))
      assert LiveTraefik.status(needed.domain) == {:ok, 200}
    end

    # The name is in a file in a volume, which HIAB does not read.
    test "goes down when HIAB cannot know, and the message says so" do
      needed = app!("isolationa")

      needy =
        app!("isolationb",
          command: needing("$(cat /data/need)"),
          volumes: [%{"source" => "hiabtest-need", "container_path" => "/data"}]
        )

      write_volume!("hiabtest-need", "need", address(needed))
      insert(:user, role: :admin)
      [_, old] = for app <- [needed, needy], do: deployed_before!(app)

      everything_runs!()

      failed = fn ->
        {:ok, status} = RouteMove.status()
        for entry <- status.failed, do: {entry.deployment.id, entry.reason}
      end

      assert eventually(failed, &match?([_], &1), 180)
      [{id, reason}] = failed.()
      assert id == needy.id
      assert moved_ids(failed: 1) == [needed.id]
      [body] = for %{body: body, severity: "error"} <- Repo.all(Notification), do: body

      for text <- [reason, body] do
        assert text =~ "is down now"
        assert text =~ "if a file that HIAB does not see has such a name in it"
        refute text =~ needed.app_template.name
        refute text =~ "runs again"
      end

      # Docker starts it again and again, and it exits each time.
      assert eventually(
               fn -> for c <- containers(needy), do: {c["State"], c["Id"] == old} end,
               &(&1 == [{"restarting", true}])
             )
    end
  end

  # A backup stops the app while it reads the app's files, and a move replaces the app's
  # container.
  describe "a move and a backup of the same app" do
    @describetag daemon: :plain

    setup do
      SwarmTestDaemon.pull!(HelperContainer.image())
      BackupTarget.configure_local(compression: "gzip", daemon: false)

      app = app!("isolationa", volumes: [%{"path" => "/data"}])
      old = deployed_before!(app)
      assert {0, _} = exec!(old, ["sh", "-c", "echo kept > /data/note"])
      %{app: app, old: old}
    end

    test "the move waits for the backup, and then moves the app", %{app: app, old: old} do
      {:ok, hold} = Hold.acquire(reload(app), :backup)
      {:ok, _} = Hold.pause(hold)

      assert {:ok, %{"State" => %{"Running" => false}}} =
               Client.get("/containers/#{old}/json")

      {:ok, services} = DockerEngine.list_services()
      workloads = Map.new(services, &{&1.id, &1})
      RouteMove.advance(workloads, Hold.held_ids())
      assert Releases.get_active_release(app.id) == nil

      # Planned by a pass that read who has the app before the backup took it.
      release = planned_move(app)
      assert {:snooze, _} = ReleaseRunner.run(release.id, owner: "t")
      assert %{status: :planning, lease_owner: nil} = Releases.get_release(release.id)
      assert [%{"Id" => ^old}] = named("/containers/json?all=true&", "homelab_isolation")
      assert containers(app) == []

      assert {:ok, []} = Hold.release(hold)
      assert container!(app) == old
      assert {:error, {:busy, :release}} = Hold.acquire(reload(app), :backup)
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
      run!(release)
      moved!(app)
    end

    test "the backup waits for the move, and then reads what the app wrote", %{app: app} do
      release = planned_move(app)
      job = insert(:backup_job, deployment: reload(app))
      test_pid = self()

      # Asked while the move waits for the new container's route, each time it looks.
      StackDaemon.put_env(LiveTraefik,
        asked: fn -> send(test_pid, {:backup, Backups.execute_backup(job)}) end
      )

      run!(release)
      Application.put_env(:homelab, LiveTraefik, [])
      assert_received {:backup, {:waiting, %{status: :pending}}}
      assert Hold.active() == []
      moved = moved!(app)

      assert {:ok, %{status: :completed, error_message: nil} = job} = Backups.execute_backup(job)
      assert ["/data"] = Enum.map(job.manifest["mounts"], & &1["path"])
      assert container!(app) == moved
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
      assert {0, "kept"} = exec!(moved, ["cat", "/data/note"])
    end

    # As the scheduled run of every app's backup does on the first boot after an update.
    test "both get done when they start together", %{app: app} do
      events = everything_runs!()
      job = insert(:backup_job, deployment: reload(app))

      back_up = fn ->
        case Backups.execute_backup(Backups.get_backup_job(job.id) |> elem(1)) do
          {:ok, job} -> job.status
          {:waiting, _job} -> :waiting
        end
      end

      assert eventually(back_up, &(&1 == :completed), 180)
      assert eventually(fn -> moved_ids() end, &(&1 == [app.id]), 180)
      moved = moved!(app)
      assert {0, "kept"} = exec!(moved, ["cat", "/data/note"])
      assert started(events, app) in 1..3
      assert Hold.active() == []
    end

    defp moved!(app) do
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
      assert [%{"Id" => id}] = named("/containers/json?all=true&", "homelab_isolation")
      assert RouteNetwork.name(app) in container_networks(id)
      refute ingress() in container_networks(id)
      id
    end
  end

  # The settings were saved and no deploy has applied them.
  describe "an app without the check it is to have" do
    @describetag daemon: :plain

    test "is closed until its move, which adds the check" do
      app = app!("isolationa")
      old = deployed_before!(app)
      {:ok, _} = Deployments.update_deployment(reload(app), %{exposure_mode_override: "private"})

      events = everything_runs!()
      assert eventually(fn -> moved_ids() end, &(&1 == [app.id]), 180)
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))

      moved = container!(app)
      assert moved != old
      assert {:ok, %{labels: labels}} = DockerEngine.get_service(moved)
      assert SpecBuilder.unguarded_apps(reload(app), labels) == []
      assert to_string(app.id) in for({"homelab-router." <> _, id} <- labels, do: id)
      # The route opens with the release, and the next pass clears the mark.
      assert eventually(fn -> reload(app).unguarded_at end, &is_nil/1)

      # The labels that name the owner of each route are no reason to replace anything.
      nothing_more_happens!()
      assert started(events, app) == 1
      assert container!(app) == moved
    end
  end

  # Behind SSO, Traefik has nobody to ask who is signed in here, and answers 500. So 200 is
  # the app served without the check.
  for daemon <- [:plain, :swarm] do
    describe "a closed route on a daemon in #{daemon} mode" do
      @describetag daemon: daemon

      test "is the app's own, and another app on its host goes on" do
        {landing, matrix} = one_host!()
        start_supervised!({Reconciler, interval: :manual})
        behind_sso!(landing)

        assert answers!(landing, "/", "503 closed")
        only_landing_closed!(landing)

        # Traefik reads the file, the containers and the services anew, in no fixed order.
        LiveTraefik.watch!(landing.domain)
        assert {:ok, _} = Client.post("/containers/homelab-traefik/restart?t=1")
        assert eventually(fn -> LiveTraefik.ready() end, &(&1 == :ok))
        assert answers!(landing, "/ab", "204")
        only_landing_closed!(landing)
        refute "200" in LiveTraefik.watched()

        # The container of the router that is repeated for it is gone.
        {:ok, _} = Deployments.stop_deployment(reload(matrix))
        assert eventually(fn -> containers(matrix) end, &(&1 == []))

        assert answers!(landing, "/ab", "503 closed")

        # No pass runs.
        run!(planned_release(landing))
        for path <- ["/", "/a"], do: assert(answers!(landing, path, "500"))
      end

      test "is opened by the release that adds the check, before it asks for the address" do
        # As long as Traefik needs to have the router of a container that has just started.
        # Docker tells it of one at once. It asks a Swarm manager every 15 seconds.
        has_router_ms = if unquote(daemon) == :swarm, do: 20_000, else: 5_000

        for {key, value} <- [
              await_health_stable_ms: has_router_ms,
              url_probe: LiveTraefik,
              verify_url_timeout_ms: 15_000,
              verify_url_interval_ms: 500
            ],
            do: StackDaemon.put_env(key, value)

        app = app!("isolationa")
        run!(planned_release(app))
        assert answers!(app, "/", "200")
        start_supervised!({Reconciler, interval: :manual})
        LiveTraefik.watch!(app.domain)
        assert eventually(fn -> LiveTraefik.watched() end, &(&1 == ["200"]))

        # The container is taken off Traefik's network just before, so a request can hang.
        behind_sso!(app)
        assert eventually(fn -> LiveTraefik.watched() end, &(List.last(&1) == "503 closed"))

        release = planned_release(app)
        run!(release)
        steps = Releases.get_release(release.id).steps

        assert %{status: :completed, resource_handle: %{"verified" => true, "status" => 500}} =
                 Enum.find(steps, &(&1.type == :verify_public_url))

        assert ["200" | later] = LiveTraefik.watched()
        assert List.last(later) == "500"
        refute "200" in later
      end

      test "is closed again before a move that fails gives the app its old container back" do
        StackDaemon.put_env(:route_move_timeout_ms, 10_000)
        app = app!("isolationa")
        old = deployed_before!(app)
        start_supervised!({Reconciler, interval: :manual})
        :ok = Reconciler.sync_now(60_000)
        set_to_sso!(app)

        LiveTraefik.watch!(app.domain)
        assert eventually(fn -> LiveTraefik.watched() end, &(&1 == ["200"]))

        # It answered 200, and does not once it has the check.
        release = Releases.get_active_release(app.id) || planned_move(app)
        assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")
        if unquote(daemon) == :plain, do: assert(container!(app) == old)

        assert answers!(app, "/", "503 closed")
        assert ["200" | later] = LiveTraefik.watched()
        assert "500" in later
        refute "200" in later
      end
    end
  end

  describe "a closed route of a container with more routes than that" do
    @describetag daemon: :plain

    # Releases v0.0.24 to v0.0.34 wrote no check on the route of a path. None said whose a
    # route is.
    test "is closed with those that an older version made and the settings have no more" do
      app =
        app!("isolationa",
          access: :private,
          command: answering(200),
          extra_routes: [%{"path_prefix" => "/app", "port" => @port}]
        )

      deployed_before!(app, fn labels ->
        labels
        |> Map.reject(fn {key, _} -> String.starts_with?(key, "homelab-router.") end)
        |> Map.delete("traefik.http.routers.isolationa-example-test-app.middlewares")
      end)

      assert answers!(app, "/app", "200")
      {:ok, _} = Deployments.update_deployment(reload(app), %{extra_routes: []})
      start_supervised!({Reconciler, interval: :manual})
      :ok = Reconciler.sync_now(60_000)

      for path <- ["/app", "/"], do: assert(answers!(app, path, "503 closed"))
    end

    # The container is off Traefik's network meanwhile, and so is the other app in it.
    test "is that of an app behind a VPN container, until that one is deployed" do
      vpn =
        app!("isolationvpn",
          slug: "vpn",
          domain: nil,
          access: :service,
          netns_donor_kind: "gluetun",
          command: ["sleep", "100000"]
        )

      [films, series] =
        for {slug, port} <- [{"films", 7878}, {"series", 8989}] do
          app!("isolationvpn",
            tenant: vpn.tenant,
            slug: slug,
            domain: "#{slug}.example.test",
            network_parent_id: vpn.id,
            port: port
          )
        end

      assert {:ok, release} = Deployments.redeploy_netns_stack(reload(vpn))
      run!(release)
      for app <- [films, series], do: assert(answers!(app, "/", "200"))

      start_supervised!({Reconciler, interval: :manual})
      behind_sso!(films)
      assert answers!(films, "/", "503 closed")
      refute "503 closed" in LiveTraefik.answers(series.domain, "/", 1)

      assert {:ok, release} = Deployments.redeploy_netns_stack(reload(vpn))
      run!(release)
      assert answers!(films, "/", "500")
      assert answers!(series, "/", "200")
    end
  end

  describe "an address that another app has now" do
    @describetag daemon: :plain

    # The old app answers 200 and the new one 204.
    test "is closed while the old container runs, and the new app's once that is down" do
      old = app!("isolationa", command: answering(200))
      run!(planned_release(old))
      assert answers!(old, "/", "200")

      {:ok, _} =
        Deployments.update_deployment(reload(old), %{
          domain: nil,
          exposure_mode_override: "service"
        })

      start_supervised!({Reconciler, interval: :manual})
      :ok = Reconciler.sync_now(60_000)
      assert answers!(old, "/", "503 closed")

      new = app!("isolationb", domain: old.domain, access: :private, command: answering(204))
      LiveTraefik.watch!(old.domain)
      run!(planned_release(new))
      :ok = Reconciler.sync_now(60_000)
      assert answers!(new, "/", "503 closed")
      assert reload(new).closed_by_id == old.id

      assert {:ok, _} = Client.post("/containers/#{container!(old)}/stop?t=1")
      :ok = Reconciler.sync_now(60_000)
      assert answers!(new, "/", "204")
      assert reload(new).closed_by_id == nil
      refute "200" in LiveTraefik.watched()
    end
  end

  # An app with a path on the host of another, one character longer than one of that, and a
  # much longer one.
  defp one_host! do
    landing =
      app!("isolationa",
        command: answering(200),
        extra_routes: [%{"path_prefix" => "/a", "port" => @port}]
      )

    paths = for path <- ["/ab", "/.well-known/matrix"], do: %{"path_prefix" => path}

    matrix =
      app!("isolationb",
        command: answering(204),
        additional_domains: Enum.map(paths, &Map.put(&1, "host", landing.domain))
      )

    for app <- [landing, matrix], do: run!(planned_release(app))
    for path <- ["/", "/a"], do: assert(answers!(landing, path, "200"))
    for path <- ["/ab", "/.well-known/matrix"], do: assert(answers!(landing, path, "204"))

    {landing, matrix}
  end

  defp only_landing_closed!(landing) do
    for {path, answer} <- [
          {"/", "503 closed"},
          {"/a", "503 closed"},
          {"/a/b", "503 closed"},
          {"/ab", "204"},
          {"/abc", "204"},
          {"/.well-known/matrix/server", "204"}
        ],
        do: assert({path, LiveTraefik.answers(landing.domain, path)} == {path, [answer]})
  end

  defp behind_sso!(app) do
    set_to_sso!(app)
    :ok = Reconciler.sync_now(60_000)
  end

  # Nothing runs at the address, so nobody is let in.
  defp set_to_sso!(app) do
    {:ok, _} = Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
    on_exit(fn -> Settings.evict("forward_auth_address") end)

    {:ok, _} =
      Deployments.update_deployment(reload(app), %{exposure_mode_override: "sso_protected"})
  end

  defp answers!(app, path, answer),
    do: eventually(fn -> LiveTraefik.answers(app.domain, path, 5) end, &(&1 == [answer]), 30)

  describe "an app that answers, but not as before" do
    @describetag daemon: :plain

    # Its settings were changed and not deployed: it asks for a password now.
    test "is put back by a move, and moved by a deploy" do
      app = app!("isolationa")
      old = deployed_before!(app)

      {:ok, _} =
        Deployments.update_deployment(reload(app), %{command_override: answering(401)})

      assert {:cancel, {:rolled_back, reason}} =
               ReleaseRunner.run(planned_move(app).id, owner: "t")

      assert reason =~ "#{app.domain} answered 200 before the move and 401 after it."
      assert reason =~ "deploy the app"
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
      assert container!(app) == old

      run!(planned_release(app))
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 401}))
      refute ingress() in container_networks(container!(app))
    end
  end

  # Its container is called by the slug it had.
  describe "an app whose space got another slug" do
    @describetag daemon: :plain

    test "has one container after a move that failed, and after a deploy" do
      app = app!("isolationa")
      old = deployed_before!(app)
      release = planned_move(app)
      {:ok, _} = Tenants.update_tenant(app.tenant, %{slug: "isolationrenamed"})
      {:ok, _} = Deployments.update_deployment(reload(app), %{routed_port: 9})

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")
      assert container!(app) == old
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))

      :ok = RouteMove.retry_failed()
      on_exit(fn -> Settings.evict("route_move_retried_release") end)
      {:ok, _} = Deployments.update_deployment(reload(app), %{routed_port: @port})
      {:ok, services} = DockerEngine.list_services()
      RouteMove.advance(Map.new(services, &{&1.id, &1}), MapSet.new())
      assert Releases.get_active_release(app.id) == nil
      assert {:ok, %{held: [%{reason: reason}]}} = RouteMove.status()
      assert reason =~ "homelab_tenant_isolationa"

      run!(planned_release(app))
      new = container!(app)
      assert new != old
      assert [_only] = named("/containers/json?all=true&", "web-isolationa")

      assert Enum.sort(container_networks(new)) ==
               Enum.sort(["homelab_tenant_isolationrenamed", RouteNetwork.name(app)])

      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
    end
  end

  # Traefik asks it about every request to an app behind sign-in, by its container's name.
  describe "the app that answers forward auth, without a domain" do
    @describetag daemon: :plain

    test "still answers Traefik once both have moved" do
      outpost = app!("isolationa", domain: nil, access: :service)
      {:ok, _} = Settings.set("forward_auth_address", "http://#{address(outpost)}/")
      on_exit(fn -> Settings.evict("forward_auth_address") end)
      app = app!("isolationb", access: :sso_protected)
      for app <- [outpost, app], do: deployed_before!(app)

      everything_runs!()
      ids = Enum.sort([outpost.id, app.id])
      assert eventually(fn -> Enum.sort(moved_ids()) end, &(&1 == ids), 180)

      refute ingress() in container_networks(container!(outpost))
      assert LiveTraefik.status(app.domain) == {:ok, 200}

      # The check of every pass takes Traefik off the networks it has no use for.
      assert :ok = Infrastructure.sync_traefik_networks()
      assert LiveTraefik.status(app.domain) == {:ok, 200}
    end
  end

  # A container is put on the networks it was given when it starts, so one joined later shows
  # as a connect after the start.
  for daemon <- [:plain, :swarm] do
    describe "a new Traefik on a daemon in #{daemon} mode" do
      @describetag daemon: daemon

      test "starts on the networks of the apps" do
        apps = for space <- ~w(isolationa isolationb), do: app!(space)
        for app <- apps, do: run!(planned_release(app))
        hiabs_own_traefik!()
        events = record_events!(["start", "connect"])

        assert {:ok, :started} = Infrastructure.ensure_traefik()
        assert {:ok, %{"Id" => id}} = Client.get("/containers/homelab-traefik/json")
        started? = &match?(%{"Action" => "start", "Actor" => %{"ID" => ^id}}, &1)
        assert eventually(fn -> Agent.get(events, & &1) end, &Enum.any?(&1, started?))

        for app <- apps,
            do: assert(RouteNetwork.name(app) in container_networks("homelab-traefik"))

        {_before, [_start | later]} =
          events |> Agent.get(& &1) |> Enum.split_while(&(!started?.(&1)))

        assert for(
                 %{"Action" => "connect", "Actor" => %{"Attributes" => attrs}} <- later,
                 attrs["container"] == id,
                 do: attrs["name"]
               ) == []

        for app <- apps,
            do: assert(eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200})))
      end
    end
  end

  describe "HIAB's first minute after an update" do
    @describetag daemon: :plain

    # The Traefik that was left publishes no port, so it is replaced: by the provisioner two
    # seconds after boot, and by the first release of an app with a route. It takes a while
    # to stop, as one with connections open does.
    @tag traefik_flags: [
           "--entrypoints.websecure.transport.lifecycle.requestacceptgracetimeout=6s"
         ]
    test "replaces Traefik once, and moves nothing before that" do
      hiabs_own_traefik!()
      apps = for space <- ~w(isolationa isolationb), do: app!(space)
      for app <- apps, do: deployed_before!(app)

      start_supervised!(GatewayProvisioner)
      events = everything_runs!()

      ids = Enum.sort(Enum.map(apps, & &1.id))
      assert eventually(fn -> Enum.sort(moved_ids()) end, &(&1 == ids), 180)

      assert [started_at] =
               for(
                 %{"Action" => "start", "time" => at, "Actor" => actor} <-
                   Agent.get(events, & &1),
                 actor["Attributes"]["name"] == "homelab-traefik",
                 do: DateTime.from_unix!(at)
               )

      assert GatewayProvisioner.last_result() == {:ok, :started}

      for %{inserted_at: planned_at} <- Repo.all(Release),
          do:
            assert(
              DateTime.compare(DateTime.from_naive!(planned_at, "Etc/UTC"), started_at) != :lt
            )

      for app <- apps,
          do:
            assert(eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}), 30))
    end

    # Each replacement that is tried stops the Traefik that runs, and every app's traffic.
    test "moves nothing while Traefik cannot be replaced, and leaves it running" do
      hiabs_own_traefik!()
      app = app!("isolationa")
      deployed_before!(app)

      start_container!("hiabtest-port443", %{
        "Image" => @image,
        "Cmd" => ["sleep", "100000"],
        "ExposedPorts" => %{"443/tcp" => %{}},
        "HostConfig" => %{"PortBindings" => %{"443/tcp" => [%{"HostPort" => "443"}]}}
      })

      start_supervised!(GatewayProvisioner)
      events = everything_runs!()
      assert eventually(fn -> GatewayProvisioner.settled?() end, & &1, 120)
      assert {:error, _} = GatewayProvisioner.last_result()
      tried = length(traefik_starts(events))

      nothing_more_happens!()

      assert length(traefik_starts(events)) == tried
      assert moved_ids() == []
      assert LiveTraefik.status(app.domain) == {:ok, 200}
      assert {:ok, %{blocked: blocked, waiting: [_]}} = RouteMove.status()
      assert blocked =~ "has to be replaced first"
      assert blocked =~ "443"
      refute blocked =~ "{:"

      assert {:ok, _} = Client.delete("/containers/hiabtest-port443?force=true")
      GenServer.call(GatewayProvisioner, :ensure_now, 60_000)
      assert GatewayProvisioner.last_result() == {:ok, :started}
      assert eventually(fn -> moved_ids() end, &(&1 == [app.id]), 120)
    end
  end

  # A bridge gives the host a route, so these addresses matter outside a swarm.
  describe "the addresses of networks" do
    @describetag daemon: :plain
    @for_apps "172.16.0.0/17"
    @for_spaces "172.16.128.0/17"

    setup do
      StackDaemon.put_env(:host_routes, HostRoutes)
      KnownRoutes.forget()

      on_exit(fn ->
        KnownRoutes.forget()
        Settings.evict(NetworkRange.setting())
      end)
    end

    test "are in the range for the 21st app as for the first, and for its space" do
      for n <- 1..20,
          do: assert(:ok = Network.ensure_for_workload("#{RouteNetwork.prefix()}90000#{n}"))

      app = app!("isolationmany")
      run!(planned_release(app))

      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
      assert subnet(RouteNetwork.name(app)) == "172.16.5.0/26"
      assert [_] = containers(app)

      assert subnet("homelab_tenant_isolationmany") == "172.16.128.0/24"
    end

    # What an app is told to trust (`NetworkRange.halves/1`) is where Traefik comes from,
    # and nothing else the app is reached from.
    test "of Traefik are trusted by an app, and those of a container in its space are not" do
      app = app!("isolationtrust")
      run!(planned_release(app))
      beside!("isolationtrust")
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))

      beside = address_on("hiabtest-isolationtrust", "homelab_tenant_isolationtrust")
      traefik = address_on("homelab-traefik", RouteNetwork.name(app))
      assert {:ok, %{apps: trusted, spaces: spaces}} = NetworkRange.halves(NetworkRange.get())

      assert {trusted.range, spaces.range} == {@for_apps, @for_spaces}
      assert {inside?(traefik, @for_apps), inside?(beside, @for_apps)} == {true, false}
      assert inside?(beside, @for_spaces)

      # These are the addresses the app sees.
      assert {0, _} =
               exec!("hiabtest-isolationtrust", ["wget", "-qO", "/dev/null", url(app)])

      log = log(app)
      assert log =~ "#{traefik} - - "
      assert log =~ "#{beside} - - "
    end

    test "stay those of Docker for a space from an older version, for its next app too" do
      space = "isolationold"
      network = SpecBuilder.tenant_network(%{slug: space})

      assert {:ok, _} =
               Client.post("/networks/create", %{"Name" => network, "Driver" => "bridge"})

      before = subnet(network)
      refute inside?(before, "172.16.0.0/16")

      # Nothing is free for spaces, and this one needs nothing.
      host_route!("#{@for_spaces} via #{beyond_bridge()}")
      first = app!(space)
      run!(planned_release(first))
      next = app!(space, tenant: first.tenant, slug: "next", domain: "next.example.test")
      run!(planned_release(next))

      for app <- [first, next],
          do: assert(eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200})))

      assert subnet(network) == before
      assert network in container_networks(container!(next))

      # A space that has no network yet does.
      new = planned_release(app!("isolationnone"))
      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(new.id, owner: "t")
      message = Releases.get_release(new.id).error_message
      assert message =~ "covers all of #{@for_spaces}, the half of HIAB's range for spaces"
      refute message =~ "\\\""
      assert networks_named("homelab_tenant_isolationnone") == []
    end

    test "pass over a route of the host to somewhere else" do
      host_route!("172.16.0.0/25 via #{beyond_bridge()}")
      app = app!("isolationbeside")
      run!(planned_release(app))

      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))
      assert subnet(RouteNetwork.name(app)) == "172.16.0.128/26"
    end

    test "are nobody's while a route covers the range: no app is put on another network" do
      [moved, tried, waiting, new] =
        for space <- ~w(isolationmoved isolationtried isolationwaits isolationnew),
            do: app!(space)

      run!(planned_release(moved))
      [old, other] = for app <- [tried, waiting], do: deployed_before!(app)
      # Before the route appears: none is planned while it is there.
      move = planned_move(tried)
      host_route!("172.16.0.0/16 via #{beyond_bridge()}")
      KnownRoutes.forget()

      release = planned_release(new)
      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")

      message = Releases.get_release(release.id).error_message
      assert message =~ ~s(The route "172.16.0.0/16 via)
      assert message =~ "covers all of #{@for_apps}"
      assert message =~ "Settings → Infrastructure → Network addresses"
      assert containers(new) == []

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(move.id, owner: "t")

      # None is tried while this lasts.
      everything_runs!()
      for _pass <- 1..2, do: :ok = Reconciler.sync_now(60_000)
      for app <- [tried, waiting], do: assert(Releases.get_active_release(app.id) == nil)
      assert {:ok, %{failed: [], waiting: [_, _]}} = RouteMove.status()
      blocked_by!("172.16.0.0/16 via")

      for {app, container} <- [{tried, old}, {waiting, other}] do
        assert container!(app) == container
        assert ingress() in container_networks(container)
      end

      assert networks_named(RouteNetwork.prefix()) == [RouteNetwork.name(moved)]
      for app <- [moved, tried, waiting], do: assert(LiveTraefik.status(app.domain) == {:ok, 200})
    end

    test "change for an app that is stopped and started after the range did" do
      [first, second] = for space <- ~w(isolationearly isolationlate), do: app!(space)
      run!(planned_release(first))
      assert subnet(RouteNetwork.name(first)) == "172.16.0.0/26"

      assert :ok = NetworkRange.put("10.60.0.0/16")
      run!(planned_release(second))
      assert subnet(RouteNetwork.name(second)) == "10.60.0.0/26"

      # A deploy of an app that runs keeps the network it has.
      run!(planned_release(first))
      assert subnet(RouteNetwork.name(first)) == "172.16.0.0/26"

      assert {:ok, _} = Deployments.stop_deployment(reload(first))
      assert {:ok, start} = Deployments.start_deployment(reload(first))
      run!(start)

      assert subnet(RouteNetwork.name(first)) == "10.60.0.64/26"

      for app <- [first, second],
          do: assert(eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200})))
    end

    test "change for an app behind a VPN container when that is stopped and started" do
      vpn =
        app!("isolationvpn",
          slug: "vpn",
          domain: nil,
          access: :service,
          netns_donor_kind: "gluetun",
          command: ["sleep", "100000"]
        )

      app = app!("isolationvpn", tenant: vpn.tenant, network_parent_id: vpn.id)
      assert {:ok, release} = Deployments.redeploy_netns_stack(reload(vpn))
      run!(release)
      assert subnet(RouteNetwork.name(vpn)) == "172.16.0.0/26"
      assert RouteNetwork.name(vpn) in container_networks(container!(vpn))

      assert :ok = NetworkRange.put("10.60.0.0/16")
      assert {:ok, _} = Deployments.stop_deployment(reload(vpn))
      assert {:ok, start} = Deployments.start_deployment(reload(vpn))
      run!(start)

      assert subnet(RouteNetwork.name(vpn)) == "10.60.0.0/26"
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 200}))

      # The VPN's firewall lets answers out to the networks this names.
      assert {:ok, %{"Config" => %{"Env" => env}}} =
               Client.get("/containers/#{container!(vpn)}/json")

      assert [allowed] = for("FIREWALL_OUTBOUND_SUBNETS=" <> allowed <- env, do: allowed)

      # The space keeps the network it has.
      assert Enum.sort(String.split(allowed, ",")) == ["10.60.0.0/26", "172.16.128.0/24"]
    end

    test "come from the range for every app of an older version, with the routes read once" do
      StackDaemon.put_env(:host_routes_ms, 5 * 60_000)
      apps = for space <- ~w(isolationa isolationb isolationc), do: app!(space)
      for app <- apps, do: deployed_before!(app)

      # HIAB starts, and has not read the routes: the older version never did.
      KnownRoutes.forget()
      events = everything_runs!()
      ids = Enum.sort(Enum.map(apps, & &1.id))
      assert eventually(fn -> Enum.sort(moved_ids()) end, &(&1 == ids), 300)

      subnets =
        for app <- apps do
          subnet = subnet(RouteNetwork.name(app))
          assert {subnet, inside?(subnet, @for_apps)} == {subnet, true}
          assert LiveTraefik.status(app.domain) == {:ok, 200}
          subnet
        end

      assert subnets == Enum.uniq(subnets)

      helpers =
        for %{"Action" => "start", "Actor" => %{"Attributes" => %{"homelab.helper" => purpose}}} <-
              Agent.get(events, & &1),
            do: purpose

      assert helpers == ["host-routes"]
    end

    # The range is in .env before the version that moves apps starts for the first time.
    test "are in the range .env names from the first move on, and none moves for one in use" do
      app = app!("isolationa")
      old = deployed_before!(app)
      on_exit(fn -> System.delete_env("HOMELAB_NETWORK_RANGE") end)
      System.put_env("HOMELAB_NETWORK_RANGE", "10.60.0.0/16")
      host_route!("10.60.4.0/24 via #{beyond_bridge()}")
      KnownRoutes.forget()

      everything_runs!()
      for _pass <- 1..3, do: :ok = Reconciler.sync_now(60_000)
      blocked_by!(~r{HOMELAB_NETWORK_RANGE cannot be used\. .* the route "10\.60\.4\.0/24 via})
      assert {:ok, %{waiting: [_], failed: []}} = RouteMove.status()
      assert container!(app) == old
      assert networks_named(RouteNetwork.prefix()) == []
      assert LiveTraefik.status(app.domain) == {:ok, 200}

      System.put_env("HOMELAB_NETWORK_RANGE", "10.70.0.0/16")
      assert eventually(fn -> moved_ids() end, &(&1 == [app.id]), 120)
      assert subnet(RouteNetwork.name(app)) == "10.70.0.0/26"
      assert NetworkRange.get() == "10.70.0.0/16"
      refute NetworkRange.pending?()
      assert LiveTraefik.status(app.domain) == {:ok, 200}
    end

    # While a pass of the reconciler reads the routes, the reason is that they are being read.
    defp blocked_by!(what) do
      reason = fn ->
        {:ok, %{blocked: blocked}} = RouteMove.status()
        to_string(blocked)
      end

      assert eventually(reason, &(&1 =~ what), 30)
    end

    defp subnet(network) do
      assert {:ok, %{"IPAM" => %{"Config" => [%{"Subnet" => subnet, "Gateway" => gateway}]}}} =
               Client.get("/networks/#{network}")

      {:ok, {first, _length}} = Cidr.parse(subnet)
      assert gateway == Cidr.format_address(first + 1)
      subnet
    end

    defp url(app), do: "http://" <> address(app) <> "/"

    defp address_on(container, network), do: endpoints(container)[network]["IPAddress"]

    defp inside?(text, range) do
      [block, range] = for text <- [text, range], do: text |> Cidr.parse() |> elem(1)
      Cidr.covers?(range, block)
    end

    defp networks_named(prefix),
      do: for(%{"Name" => name} <- named("/networks?", prefix), do: name)

    # An address on the daemon's own bridge, which no container has.
    defp beyond_bridge do
      assert {:ok, %{"IPAM" => %{"Config" => [%{"Gateway" => gateway} | _]}}} =
               Client.get("/networks/bridge")

      {:ok, {address, _length}} = Cidr.parse(gateway)
      "#{Cidr.format_address(address + 200)} dev docker0"
    end

    defp host_route!(route) do
      url = String.replace_prefix(ReqClient.base_url(), "http://", "tcp://")
      ip_route!(url, "add " <> route)
      on_exit(fn -> ip_route!(url, "del " <> route) end)
    end

    defp ip_route!(url, arguments) do
      {output, status} =
        System.cmd(
          "docker",
          ~w(-H #{url} run --rm --network host --cap-add NET_ADMIN #{HelperContainer.image()}) ++
            ~w(ip route) ++ String.split(arguments),
          stderr_to_stdout: true
        )

      assert status == 0, output
    end
  end

  # What HIAB tells the operator to use in place of a name of another space.
  describe "the public address of an app" do
    @describetag daemon: :plain

    test "is reached from an app in another space, by its domain or its TCP route" do
      hiabs_own_traefik!()
      assert {:ok, :started} = Infrastructure.ensure_traefik()
      assert eventually(fn -> LiveTraefik.ready() end, &(&1 == :ok))

      web = app!("isolationa")
      route = %{"host" => "db.example.test", "port" => @port}
      db = app!("isolationb", domain: nil, access: :service, tcp_routes: [route])
      lan = app!("isolationc", access: :private)
      from = app!("isolationd")
      for app <- [web, db, lan, from], do: run!(planned_release(app))

      container = container!(from)
      [host | _] = for {_, %{"Gateway" => "" <> _ = ip}} <- endpoints(container), do: ip

      for name <- [web.domain, "db.example.test", lan.domain] do
        ask = fn -> LiveTraefik.status(name, container, host) end
        assert eventually(ask, &(&1 == {:ok, 200}), 60)
      end
    end
  end

  # HIAB's Traefik has a middleware on its HTTPS entry point, and serves no app over HTTPS
  # while the file with that middleware is missing.
  describe "the check of a route behind HIAB's own Traefik" do
    @describetag daemon: :plain

    test "tells Traefik's own 404 from an answer of the app" do
      hiabs_own_traefik!()
      assert {:ok, :started} = Infrastructure.ensure_traefik()
      assert eventually(fn -> LiveTraefik.ready() end, &(&1 == :ok))

      app = app!("isolationa")
      run!(planned_release(app))
      [route] = RouteProbe.routes(reload(app))
      assert eventually(fn -> RouteProbe.answer(route) end, &(&1 == {:ok, 200}), 60)

      assert {0, _} = exec!("homelab-traefik", ["rm", "/dynamic/hold.yml"])
      assert eventually(fn -> LiveTraefik.status(app.domain) end, &(&1 == {:ok, 404}), 60)
      assert {:error, message} = RouteProbe.answer(route)
      assert message =~ "Traefik has no route for #{app.domain}"

      assert :ok = Infrastructure.ensure_hold_ingress()
      assert eventually(fn -> RouteProbe.answer(route) end, &(&1 == {:ok, 200}), 60)
    end
  end

  # HIAB's own Traefik in place of the one the setup starts, which publishes no port.
  defp hiabs_own_traefik! do
    StackDaemon.put_env(:gateway, Homelab.Gateways.Traefik)
    StackDaemon.put_env(:ingress_proxy_ensurer, nil)

    # Traefik puts the holding page in front of every route, and serves none without it.
    StackDaemon.put_env(:self_service_url, "http://hiabtest-asker:4000")
    with_dns_token!()
  end

  defp traefik_starts(events) do
    for %{"Action" => "start", "Actor" => %{"Attributes" => %{"name" => "homelab-traefik"}}} =
          event <- Agent.get(events, & &1),
        do: event
  end

  # -- HIAB, running --

  # Everything that acts on an app by itself runs, as it does in HIAB: the reconciler on its
  # tick, the listener on Docker's events, and a runner for the releases they plan. Returns
  # the events of the daemon from here on.
  defp everything_runs! do
    for {key, value} <- [await_health_stable_ms: 10_000, await_health_interval_ms: 1_000],
        do: StackDaemon.put_env(key, value)

    events = record_events!()
    start_supervised!({Task, &run_planned_releases/0})
    start_supervised!(DockerEventListener)
    start_supervised!({Reconciler, interval: @tick_ms})
    events
  end

  # A pass plans every release it has a reason for before it returns, so after three that
  # planned none there is nothing left to start.
  defp nothing_more_happens! do
    for _pass <- 1..3 do
      :ok = Reconciler.sync_now(60_000)
      active = from r in Release, where: r.status in ^Release.active_statuses()
      assert Repo.all(active) == []
    end
  end

  # HIAB starts no Traefik without a token. With no ACME email Traefik never uses it.
  defp with_dns_token! do
    previous = System.get_env("TRAEFIK_DNS_API_TOKEN")
    System.put_env("TRAEFIK_DNS_API_TOKEN", "a-token")

    on_exit(fn ->
      if previous,
        do: System.put_env("TRAEFIK_DNS_API_TOKEN", previous),
        else: System.delete_env("TRAEFIK_DNS_API_TOKEN")
    end)
  end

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

  # The apps moved so far, while no more moves than expected have failed.
  defp moved_ids(opts \\ []) do
    {:ok, status} = RouteMove.status()
    assert length(status.failed) == Keyword.get(opts, :failed, 0), inspect(status.failed)
    Enum.map(status.moved, & &1.deployment.id)
  end

  # Every container the daemon starts from now on, and every one it takes off a network.
  defp record_events!(actions \\ ["start", "disconnect"]) do
    events = start_supervised!({Agent, fn -> [] end})
    test_pid = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, response} =
           Client.stream_events(%{
             "type" => ["container", "network"],
             "event" => actions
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
    tenant = Keyword.get_lazy(opts, :tenant, fn -> insert(:tenant, name: space, slug: space) end)
    port = to_string(Keyword.get(opts, :port, @port))

    template =
      insert(:app_template,
        slug: Keyword.get(opts, :slug, "web-#{space}"),
        netns_donor_kind: opts[:netns_donor_kind],
        image: @image,
        exposure_mode: Keyword.get(opts, :access, :public),
        required_env: [],
        default_env: Keyword.get(opts, :env, %{}),
        volumes: Keyword.get(opts, :volumes, []),
        command: Keyword.get(opts, :command, ["python", "-m", "http.server", port]),
        ports: [%{"internal" => port, "role" => "web"}],
        health_check: %{},
        resource_limits: %{}
      )

    :deployment
    |> insert(
      [
        tenant: tenant,
        app_template: template,
        domain: Keyword.get(opts, :domain, "#{space}.example.test"),
        status: :pending
      ] ++
        Keyword.take(opts, ~w(id tcp_routes network_parent_id extra_routes additional_domains)a)
    )
    |> reload()
  end

  # An app whose environment names `other`, and which exits when it cannot connect to it.
  defp needing!(space, other, opts \\ []),
    do: app!(space, [env: %{"NEEDS" => address(other)}, command: needing("$NEEDS")] ++ opts)

  @connect "import socket, sys; socket.create_connection(sys.argv[1].split(':'), 3).close()"

  defp needing(address) do
    [
      "sh",
      "-c",
      ~s(python -c "#{@connect}" "#{address}" || exit 4; exec python -m http.server #{@port})
    ]
  end

  # A server that gives every request `status`.
  defp answering(status) do
    server =
      "import http.server as h\n" <>
        "class A(h.BaseHTTPRequestHandler):\n" <>
        "  def do_GET(s): s.send_response(#{status}); s.end_headers()\n" <>
        "h.HTTPServer(('', #{@port}), A).serve_forever()"

    ["python", "-c", server]
  end

  defp address(app), do: "#{SpecBuilder.service_name(app.tenant, app.app_template)}:#{@port}"

  # Writes `text` to the file `name` in a volume.
  defp write_volume!(volume, name, text) do
    id =
      start_container!("hiabtest-writer", %{
        "Image" => @image,
        "Cmd" => ["sh", "-c", ~s(printf %s "$TEXT" > /data/#{name})],
        "Env" => ["TEXT=#{text}"],
        "HostConfig" => %{
          "Mounts" => [%{"Type" => "volume", "Source" => volume, "Target" => "/data"}]
        }
      })

    assert {:ok, %{"StatusCode" => 0}} = Client.post("/containers/#{id}/wait")
  end

  defp reload(app), do: Deployments.get_deployment!(app.id)

  defp planned_release(app) do
    assert {:ok, release} = Deployments.deploy_release(reload(app))
    release
  end

  # The app as a release before route networks left it: on the network it shares with HIAB,
  # which its Traefik label names if it has a route, with its labels as `as` makes them.
  # Returns its container.
  defp deployed_before!(app, as \\ & &1) do
    assert {:ok, spec} = SpecBuilder.build(Deployments.with_associations(reload(app)))
    own = RouteNetwork.name(app)

    labels =
      spec.labels
      |> Map.new(fn {key, value} -> {key, if(value == own, do: ingress(), else: value)} end)
      |> as.()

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
          ~w(homelab-traefik hiabtest-asker hiabtest-watcher hiabtest-writer hiabtest-isolationone
             hiabtest-isolationthree hiabtest-isolationtrust hiabtest-port443) ++
            [@database],
        do: delete!("#{url}/containers/#{name}?force=true&v=true")

    delete!("#{url}/volumes/hiabtest-need")

    # HIAB's network too. A Swarm manager is still letting go of it when its last container
    # has gone, and then fails to attach the first container of the next test to it.
    for prefix <- ["homelab_tenant_isolation", RouteNetwork.prefix(), ingress()],
        %{"Name" => name} <- list(url, "networks", prefix),
        do: remove_network!("#{url}/networks/#{name}")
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
end
