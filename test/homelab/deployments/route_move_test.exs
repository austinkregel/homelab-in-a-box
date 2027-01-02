defmodule Homelab.Deployments.RouteMoveTest do
  @moduledoc """
  Running apps move onto their route networks one at a time, and one whose route does not
  answer afterwards is put back as it was.

  Real releases drive the real `DockerEngine` against `Homelab.Test.NetnsDaemon`. Traefik's
  answers come from that daemon's containers: a route goes to the address its container has
  on the network its label names.
  """
  use Homelab.DataCase, async: false

  # Several moves here fail on purpose; the runner logs the rollback.
  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]
  import Mox
  import Homelab.Factory

  alias Homelab.Deployments

  alias Homelab.Deployments.{
    Deployment,
    Environment,
    NetworkRange,
    OperatorAction,
    Release,
    ReleaseRunner,
    Releases,
    RouteMove,
    RouteMoveFailure,
    RouteNetwork,
    SpecBuilder
  }

  alias Homelab.Deployments.ReleaseSteps.SetAsideStack
  alias Homelab.Docker.{HostRoutesStub, KnownRoutes, Network}
  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.TraefikAccessStub
  alias Homelab.Notifications.Notification
  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Repo
  alias Homelab.Services.{GatewayProvisioner, Reconciler}
  alias Homelab.Settings
  alias Homelab.StackDaemon
  alias Homelab.Tenants
  alias Homelab.Test.{DeployedLabels, NetnsDaemon}

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)

    env = [
      orchestrator: DockerEngine,
      docker_client: Homelab.Mocks.DockerClient,
      ingress_proxy_ensurer: fn -> {:ok, :already_running} end,
      await_health_interval_ms: 1,
      await_health_timeout_ms: 200
    ]

    previous = for {key, _} <- env, do: {key, Application.fetch_env(:homelab, key)}
    for {key, value} <- env, do: Application.put_env(:homelab, key, value)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:homelab, key, v)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.DnsProvider, :create_record, fn _zone, _record -> {:ok, %{id: "1"}} end)
    stub(Homelab.Mocks.DnsProvider, :update_record, fn _zone, _id, _record -> {:ok, %{}} end)
    stub(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, _id -> :ok end)
    stage(daemon)

    %{daemon: daemon, tenant: insert(:tenant, slug: "media")}
  end

  # Traefik running, answering for every route it has a container for, except the hosts in
  # `broken` (a list, or a function that gives one), which it answers with a 502.
  defp stage(daemon, broken \\ []) do
    broken = if is_function(broken), do: broken, else: fn -> broken end

    TraefikAccessStub.stage(%{
      ready: fn -> :ok end,
      backends: fn _protocol, name -> {:ok, NetnsDaemon.backends(daemon, name)} end,
      hold_open: fn _host -> :ok end,
      reach: fn host ->
        status = if host in broken.(), do: 502, else: 200
        {:ok, %{url: "https://#{host}/", status: status, served_by: :app, hold_state: nil}}
      end
    })
  end

  # Traefik gets no answer from the hosts in `before`, and none from those in `hosts` once a
  # new container is made for `app`.
  defp breaks_when_moved(daemon, app, hosts, before \\ []) do
    moved = :atomics.new(1, [])
    stage(daemon, fn -> if :atomics.get(moved, 1) == 1, do: hosts, else: before end)
    NetnsDaemon.on_create(daemon, app.id, fn -> :atomics.put(moved, 1, 1) end)
  end

  defp app(tenant, slug, attrs \\ []) do
    {template, attrs} = Keyword.pop(attrs, :template, [])

    template =
      insert(
        :app_template,
        Keyword.merge(
          [
            slug: slug,
            image: "#{slug}:1",
            image_origin: :registry,
            exposure_mode: :public,
            required_env: [],
            default_env: %{},
            volumes: [],
            ports: [%{"internal" => 80, "role" => "web"}],
            health_check: %{},
            resource_limits: %{}
          ],
          template
        )
      )

    insert(
      :deployment,
      Keyword.merge(
        [tenant: tenant, app_template: template, domain: "#{slug}.example.com", status: :pending],
        attrs
      )
    )
  end

  # Brings the app up, then makes its container look like one created before route networks:
  # on the network HIAB shared with every routed app.
  defp deployed_before(daemon, deployment) do
    {:ok, release} = Deployments.reconverge_release(deployment)
    run(release)
    id = reload(deployment).external_id
    NetnsDaemon.put_on_network(daemon, id, Infrastructure.internal_network())
    {:ok, _} = Deployments.update_deployment(reload(deployment), %{status: :running})
    id
  end

  defp run(release) do
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  defp advance(held \\ []) do
    {:ok, services} = DockerEngine.list_services()
    RouteMove.advance(Map.new(services, &{&1.id, &1}), MapSet.new(held))
  end

  defp move(deployment) do
    advance()
    run(planned(deployment))
  end

  defp planned(deployment), do: Releases.get_active_release(deployment.id)
  defp reload(deployment), do: Deployments.get_deployment!(deployment.id)

  defp container(daemon, id), do: Enum.find(NetnsDaemon.containers(daemon), &(&1.id == id))

  defp listed(group) do
    {:ok, status} = RouteMove.status()
    Enum.map(Map.fetch!(status, group), & &1.deployment.id)
  end

  describe "moving an app" do
    test "puts it on its own network, off the shared one, running the same image", ctx do
      app = app(ctx.tenant, "gitea")
      old = deployed_before(ctx.daemon, app)
      image = NetnsDaemon.image_id_of(ctx.daemon, "gitea:1")
      pulls = NetnsDaemon.pulls(ctx.daemon)

      assert listed(:waiting) == [app.id]
      release = move(app)

      assert release.status == :running
      moved = container(ctx.daemon, reload(app).external_id)
      refute moved.id == old
      assert RouteNetwork.name(app) in moved.networks
      refute Infrastructure.internal_network() in moved.networks

      assert NetnsDaemon.image_id_of(ctx.daemon, "gitea:1") == image
      assert NetnsDaemon.pulls(ctx.daemon) == pulls

      assert container(ctx.daemon, old) == nil
      assert NetnsDaemon.overlap(ctx.daemon) == []
      assert listed(:moved) == [app.id]
      assert listed(:waiting) == []
    end

    # An app without a healthcheck, on which the reconciler would otherwise wait to be up
    # for a while, with its route cut.
    test "is running, with its route, from the moment its move ends", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)

      # What the event listener records when the previous container is set aside.
      NetnsDaemon.on_create(ctx.daemon, app.id, fn ->
        {:ok, _} = Deployments.transition_status(app, :stopped, [:running, :pending])
      end)

      assert move(app).status == :running
      moved = reload(app)
      assert moved.status == :running

      start_supervised!({Reconciler, interval: :manual})
      :ok = Reconciler.sync_now(10_000)

      assert reload(app).status == :running
      assert RouteNetwork.name(app) in container(ctx.daemon, moved.external_id).networks
    end

    test "touches neither its name nor its DNS records", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)

      types = Enum.map(move(app).steps, & &1.type)

      for type <- [:sync_domain, :publish_dns, :verify_public_url], do: refute(type in types)
    end

    test "keeps the version that runs when its tag has moved since", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      running = NetnsDaemon.image_id_of(ctx.daemon, "gitea:1")
      NetnsDaemon.retag(ctx.daemon, "gitea:1")

      assert move(app).status == :running
      assert container(ctx.daemon, reload(app).external_id).image == running
    end

    test "pulls the image chosen in its settings when that is not the one that runs", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      {:ok, _} = Deployments.update_deployment(reload(app), %{image_override: "gitea:2"})

      assert move(app).status == :running
      assert container(ctx.daemon, reload(app).external_id).image == "gitea:2"
      assert "gitea:2" in NetnsDaemon.pulls(ctx.daemon)
    end

    test "a datastore reached over a TCP route gets a network of its own too", ctx do
      db =
        app(ctx.tenant, "postgres",
          domain: nil,
          template: [exposure_mode: :service],
          tcp_routes: [%{"host" => "db.example.com", "port" => 5432}]
        )

      deployed_before(ctx.daemon, db)

      assert move(db).status == :running
      assert RouteNetwork.name(db) in container(ctx.daemon, reload(db).external_id).networks
    end
  end

  # Its access was set to SSO and no deploy has added the check, so Traefik does not serve it.
  describe "an app without the check it is to have" do
    setup ctx do
      app = app(ctx.tenant, "gitea")
      old = deployed_before(ctx.daemon, app)
      labels = Map.put(DeployedLabels.of(app), "traefik.docker.network", "homelab-iab-internal")
      NetnsDaemon.put_labels(ctx.daemon, old, labels)
      {:ok, _} = Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
      {:ok, _} = Deployments.update_deployment(app, %{exposure_mode_override: "sso_protected"})

      start_supervised!({Reconciler, interval: :manual})
      # It makes a pass of its own when it starts.
      _ = :sys.get_state(Reconciler)
      refute Infrastructure.internal_network() in container(ctx.daemon, old).networks
      Map.merge(ctx, %{app: app, old: old})
    end

    test "gets it from its move, which opens its route again", ctx do
      assert run(planned(ctx.app)).status == :running
      :ok = Reconciler.sync_now()

      moved = container(ctx.daemon, reload(ctx.app).external_id)
      assert RouteNetwork.name(ctx.app) in moved.networks
      {:ok, %{labels: labels}} = DockerEngine.get_service(moved.id)
      assert SpecBuilder.unguarded_apps(reload(ctx.app), labels) == []
      assert labels["homelab-router.gitea-example-com"] == to_string(ctx.app.id)
      assert reload(ctx.app).unguarded_at == nil
    end

    test "has its previous container back after a move that failed, still not served", ctx do
      NetnsDaemon.plan(ctx.daemon, ctx.app.id, %{exits_after_ms: 0})
      assert run(planned(ctx.app)).status == :rolled_back
      :ok = Reconciler.sync_now()

      assert reload(ctx.app).external_id == ctx.old
      assert %{state: "running", networks: networks} = container(ctx.daemon, ctx.old)
      refute Infrastructure.internal_network() in networks
      refute RouteNetwork.name(ctx.app) in networks
      assert %DateTime{} = reload(ctx.app).unguarded_at
      assert planned(ctx.app) == nil
    end

    # No pass of the reconciler runs during the move.
    test "has its route opened before the move asks it, and closed before that container runs",
         ctx do
      traefik = Infrastructure.traefik_container()
      NetnsDaemon.put_container(ctx.daemon, "traefik", traefik, ["homelab-iab-internal"])
      closed? = fn -> NetnsDaemon.file(ctx.daemon, traefik, "/dynamic/closed.yml") =~ "Host(" end
      test_pid = self()

      made = :atomics.new(1, [])

      stage(ctx.daemon, fn ->
        if :atomics.get(made, 1) == 1 do
          send(test_pid, {:asked, closed?.()})
          ["gitea.example.com"]
        else
          []
        end
      end)

      NetnsDaemon.on_create(ctx.daemon, ctx.app.id, fn ->
        send(test_pid, {:made, closed?.()})
        :atomics.put(made, 1, 1)
      end)

      NetnsDaemon.on_start(ctx.daemon, ctx.old, fn -> send(test_pid, {:back, closed?.()}) end)
      :ok = Reconciler.sync_now()

      assert run(planned(ctx.app)).status == :rolled_back
      assert_received {:made, true}
      assert_received {:asked, false}
      refute_received {:asked, true}
      assert_received {:back, true}
      assert closed?.()
    end
  end

  describe "a route that does not answer" do
    test "brings the previous container back, on the network it was on", ctx do
      app = app(ctx.tenant, "gitea")
      old = deployed_before(ctx.daemon, app)
      before = container(ctx.daemon, old)
      breaks_when_moved(ctx.daemon, app, ["gitea.example.com"])

      release = move(app)

      assert release.status == :rolled_back
      assert release.error_message == "Traefik gets no answer from gitea.example.com (502)."
      assert container(ctx.daemon, old) == before
      assert Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id) == [old]
      assert %{external_id: ^old, status: :running} = reload(app)

      assert NetnsDaemon.backends(ctx.daemon, "gitea-example-com") != []

      assert {:ok, %{failed: [%{reason: reason}]}} = RouteMove.status()
      assert reason == release.error_message

      assert Enum.count(Repo.all(Notification), &(&1.body =~ "gitea.example.com (502)")) == 1
    end

    test "is not tried again until someone asks, and then is", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      breaks_when_moved(ctx.daemon, app, ["gitea.example.com"])
      move(app)

      advance()
      assert planned(app) == nil
      assert listed(:failed) == [app.id]

      stage(ctx.daemon)
      assert :ok = RouteMove.retry_failed()
      assert listed(:failed) == []
      assert listed(:waiting) == [app.id]

      assert move(app).status == :running
      assert listed(:moved) == [app.id]
    end

    test "does not keep the next app from moving", ctx do
      broken = app(ctx.tenant, "gitea")
      fine = app(ctx.tenant, "wiki")
      for app <- [broken, fine], do: deployed_before(ctx.daemon, app)
      breaks_when_moved(ctx.daemon, broken, ["gitea.example.com"])

      assert move(broken).status == :rolled_back
      assert move(fine).status == :running
      assert {listed(:failed), listed(:moved)} == {[broken.id], [fine.id]}
    end

    test "is off the list once any other release moves the app", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      breaks_when_moved(ctx.daemon, app, ["gitea.example.com"])
      move(app)

      {:ok, release} = Deployments.reconverge_release(reload(app))
      assert run(release).status == :running
      assert listed(:failed) == []
    end
  end

  # Traefik answers for the app with `before`, and with each of `then` in turn, the last one
  # for good, once a new container is made for it.
  defp answers(daemon, app, before, then) do
    stage(daemon)
    moved = :atomics.new(1, [])
    asked = :atomics.new(1, [])
    staged = Application.fetch_env!(:homelab, :traefik_access_answers)

    TraefikAccessStub.stage(%{
      staged
      | reach: fn _host ->
          status =
            if :atomics.get(moved, 1) == 0,
              do: before,
              else: Enum.at(then, :atomics.add_get(asked, 1, 1) - 1, List.last(then))

          {:ok, %{url: "", status: status, served_by: :app, hold_state: nil}}
        end
    })

    NetnsDaemon.on_create(daemon, app.id, fn -> :atomics.put(moved, 1, 1) end)
  end

  describe "an app that answers, and not as before" do
    for {before, now} <- [{200, 400}, {302, 401}, {200, 500}] do
      test "#{now} instead of #{before} brings the previous container back", ctx do
        app = app(ctx.tenant, "gitea")
        old = deployed_before(ctx.daemon, app)
        answers(ctx.daemon, app, unquote(before), [unquote(now)])

        release = move(app)

        assert release.status == :rolled_back

        assert release.error_message =~
                 "gitea.example.com answered #{unquote(before)} before the move and " <>
                   "#{unquote(now)} after it."

        assert release.error_message =~ "deploy the app to move it with the new answer"
        assert Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id) == [old]
        assert listed(:failed) == [app.id]

        # Asking for the move again asks the same of it.
        assert :ok = RouteMove.retry_failed()
        answers(ctx.daemon, app, unquote(before), [unquote(now)])
        assert move(app).status == :rolled_back
      end
    end

    test "is waited for: it may say 503 while it starts", ctx do
      StackDaemon.put_env(:route_move_timeout_ms, 5_000)
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      answers(ctx.daemon, app, 200, [503, 503, 503, 200])

      assert move(app).status == :running
      assert listed(:moved) == [app.id]
    end

    test "is moved when it did no better before", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      answers(ctx.daemon, app, 401, [404])

      assert move(app).status == :running
    end

    # A login switched on and saved, say. The operator asked for what the deploy brings.
    test "is moved by a deploy the operator starts, whatever it answers", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      answers(ctx.daemon, app, 200, [401])
      assert move(app).status == :rolled_back

      answers(ctx.daemon, app, 200, [401])
      {:ok, release} = Deployments.reconverge_release(reload(app))
      assert run(release).status == :running
      assert RouteNetwork.name(app) in container(ctx.daemon, reload(app).external_id).networks
      assert listed(:failed) == []
    end
  end

  describe "what did not work before the move" do
    test "is not asked for afterwards, and the move says what it was", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      stage(ctx.daemon, ["gitea.example.com"])

      release = move(app)

      assert release.status == :running
      assert RouteNetwork.name(app) in container(ctx.daemon, reload(app).external_id).networks
      assert %{reason_type: "note", reason_message: note} = step(release, :record_routes)
      assert note =~ "gitea.example.com"
    end

    test "leaves the routes that did work to answer again", ctx do
      app = app(ctx.tenant, "gitea", additional_domains: [%{"host" => "git.example.org"}])
      old = deployed_before(ctx.daemon, app)

      breaks_when_moved(ctx.daemon, app, ["git.example.org", "gitea.example.com"], [
        "git.example.org"
      ])

      release = move(app)

      assert release.status == :rolled_back
      assert release.error_message =~ "gitea.example.com"
      assert reload(app).external_id == old
    end

    test "still has to be sent to the app's own network", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)

      TraefikAccessStub.stage(%{
        ready: fn -> :ok end,
        backends: fn _protocol, _name -> {:ok, ["192.0.2.9"]} end,
        reach: fn _host -> {:error, :timeout} end
      })

      release = move(app)
      assert release.status == :rolled_back
      assert release.error_message =~ "192.0.2.9"
    end

    # Traefik leaves an unhealthy container out, so it has no route to say anything about.
    test "is nothing Traefik knows of, for a container that was not healthy", ctx do
      app = app(ctx.tenant, "gitea", template: [health_check: %{"path" => "/health"}])
      deployed_before(ctx.daemon, app)
      old = reload(app).external_id
      NetnsDaemon.put_health(ctx.daemon, old, ["unhealthy"])
      NetnsDaemon.plan(ctx.daemon, app.id, %{health: ["unhealthy"]})

      TraefikAccessStub.stage(%{
        ready: fn -> :ok end,
        backends: fn _protocol, _name -> {:error, :no_route} end,
        reach: fn _host -> {:ok, %{status: 404, served_by: :app}} end
      })

      release = move(app)
      assert release.status == :running
      assert step(release, :await_health).status == :skipped
      assert container(ctx.daemon, old) == nil
      assert RouteNetwork.name(app) in container(ctx.daemon, reload(app).external_id).networks
    end
  end

  describe "an app that is slow to start" do
    test "is given the time of a move, not that of a deploy", ctx do
      app = app(ctx.tenant, "gitea", template: [health_check: %{"path" => "/health"}])
      deployed_before(ctx.daemon, app)
      Application.put_env(:homelab, :await_health_timeout_ms, 1)
      StackDaemon.put_env(:route_move_timeout_ms, 5_000)

      NetnsDaemon.plan(ctx.daemon, app.id, %{
        health: List.duplicate("starting", 20) ++ ["healthy"]
      })

      # It answers once before the move, and then not until it has been asked for a while.
      asked = :counters.new(1, [])

      stage(ctx.daemon, fn ->
        :counters.add(asked, 1, 1)
        if :counters.get(asked, 1) in 2..20, do: ["gitea.example.com"], else: []
      end)

      assert move(app).status == :running
      assert :counters.get(asked, 1) == 21
    end

    test "has five minutes", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      previous = Application.fetch_env!(:homelab, :route_move_timeout_ms)
      Application.delete_env(:homelab, :route_move_timeout_ms)
      on_exit(fn -> Application.put_env(:homelab, :route_move_timeout_ms, previous) end)

      advance()

      for type <- [:app_container, :await_health, :verify_route],
          do: assert(step(planned(app), type).resource_handle["timeout_ms"] == 300_000)
    end
  end

  test "a host changed in the settings during a move does not undo it", ctx do
    app = app(ctx.tenant, "gitea")
    deployed_before(ctx.daemon, app)

    NetnsDaemon.on_create(ctx.daemon, app.id, fn ->
      {:ok, _} = Deployments.update_deployment(reload(app), %{domain: "new.example.com"})
    end)

    release = move(app)
    assert release.status == :running
    assert step(release, :verify_route).resource_handle["hosts"] == ["gitea.example.com"]
  end

  defp step(release, type), do: Enum.find(release.steps, &(&1.type == type))

  describe "one at a time" do
    test "the next app waits for the move in progress", ctx do
      [first, second] = for slug <- ["gitea", "wiki"], do: app(ctx.tenant, slug)
      for app <- [first, second], do: deployed_before(ctx.daemon, app)

      advance()
      advance()

      assert planned(first)
      assert planned(second) == nil
      assert {listed(:moving), listed(:waiting)} == {[first.id], [second.id]}

      run(planned(first))
      advance()
      assert planned(second)
    end

    test "HIAB killed in the middle of a move finishes it when it is back", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      release = killed_at_create(ctx, app)

      assert Deployments.held_by_release?(app.id)
      assert [%{id: id}] = Releases.list_resumable_releases()
      assert id == release.id

      assert run(release).status == :running
      assert [%{state: "running", networks: networks}] = NetnsDaemon.containers(ctx.daemon)
      assert RouteNetwork.name(app) in networks
      refute Deployments.held_by_release?(app.id)
    end
  end

  describe "while a move has an app in hand" do
    # Asks for something else from inside the move, with the previous container set aside
    # and the new one not made yet, and returns what it was told.
    defp asked_during_move(ctx, app, ask) do
      test_pid = self()
      advance()
      release = planned(app)
      NetnsDaemon.on_create(ctx.daemon, app.id, fn -> send(test_pid, {:told, ask.()}) end)
      release = run(release)
      assert_received {:told, told}
      {release, told}
    end

    for ask <- [
          :start_deployment,
          :reconverge_release,
          :redeploy,
          :deploy_release,
          :stop_deployment,
          :restart_deployment,
          :destroy_deployment
        ] do
      test "#{ask} is refused, and the move finishes", ctx do
        app = app(ctx.tenant, "gitea")
        deployed_before(ctx.daemon, app)
        ask = fn -> apply(Deployments, unquote(ask), [reload(app)]) end

        {release, told} = asked_during_move(ctx, app, ask)

        assert told == {:error, {:moving_to_own_network, app.id}}
        assert release.status == :running
        assert [%{state: "running"}] = NetnsDaemon.containers(ctx.daemon)
        assert NetnsDaemon.overlap(ctx.daemon) == []
      end
    end

    test "HIAB killed in the middle leaves it in hand until the move is resumed", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      release = killed_at_create(ctx, app)

      for ask <- [:start_deployment, :reconverge_release, :stop_deployment],
          do:
            assert(
              apply(Deployments, ask, [reload(app)]) ==
                {:error, {:moving_to_own_network, app.id}}
            )

      assert run(release).status == :running
      assert {:ok, start} = Deployments.start_deployment(reload(app))
      assert run(start).status == :running
      assert [%{state: "running"}] = NetnsDaemon.containers(ctx.daemon)
    end

    test "abandoning it puts the previous container back", ctx do
      app = app(ctx.tenant, "gitea")
      old = deployed_before(ctx.daemon, app)
      release = killed_at_create(ctx, app)

      assert {:ok, %{status: :rolling_back}} = Deployments.abandon_release(release, by: "Ada")
      assert {:noop, _} = Deployments.abandon_release(release)
      release = run(release)

      assert release.status == :rolled_back
      assert release.error_message == "The move was abandoned by Ada."
      assert [%{id: ^old, state: "running"}] = NetnsDaemon.containers(ctx.daemon)
      assert %{external_id: ^old, status: :running} = reload(app)
      assert listed(:failed) == [app.id]
    end

    test "abandoning it during a step undoes it once that step is over", ctx do
      app = app(ctx.tenant, "gitea")
      old = deployed_before(ctx.daemon, app)

      {release, told} =
        asked_during_move(ctx, app, fn -> Deployments.abandon_release(planned(app)) end)

      assert {:ok, %{status: :rolling_back}} = told
      assert release.status == :rolled_back
      assert [%{id: ^old, state: "running"}] = NetnsDaemon.containers(ctx.daemon)
      assert reload(app).external_id == old
    end

    # Nothing is left to put back, so the app stays where the move put it.
    test "abandoning it once the previous container is gone keeps the new one, running", ctx do
      app = app(ctx.tenant, "gitea")
      old = deployed_before(ctx.daemon, app)
      advance()
      release = planned(app)
      NetnsDaemon.on_delete(ctx.daemon, old, fn -> Deployments.abandon_release(release) end)

      assert run(release).status == :rolled_back
      assert [%{id: new, state: "running"}] = NetnsDaemon.containers(ctx.daemon)
      assert %{external_id: ^new, status: :running} = reload(app)
      refute new == old
    end
  end

  # A move whose runner died with the previous container set aside and no other created.
  # The lease it held runs out before anything resumes the release.
  defp killed_at_create(ctx, app) do
    advance()
    release = planned(app)
    NetnsDaemon.on_create(ctx.daemon, app.id, fn -> Process.exit(self(), :kill) end)
    {pid, ref} = spawn_monitor(fn -> ReleaseRunner.run(release.id, owner: "dead") end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _killed}, 5_000

    Repo.update_all(Homelab.Deployments.Release,
      set: [lease_expires_at: ~U[2020-01-01 00:00:00Z]]
    )

    release
  end

  describe "a VPN container and the apps behind it" do
    setup ctx do
      donor =
        app(ctx.tenant, "vpn", domain: nil, template: [netns_donor_kind: "gluetun", ports: []])

      child = app(ctx.tenant, "sonarr", network_parent_id: donor.id)
      {:ok, release} = Deployments.redeploy_netns_stack(donor)
      assert run(release).status == :running

      old = reload(donor).external_id
      NetnsDaemon.put_on_network(ctx.daemon, old, Infrastructure.internal_network())

      for member <- [donor, child],
          do: {:ok, _} = Deployments.update_deployment(reload(member), %{status: :running})

      %{donor: donor, child: child, old: old}
    end

    test "move together", ctx do
      assert listed(:waiting) == [ctx.donor.id]
      assert move(ctx.donor).status == :running

      donor = reload(ctx.donor)
      child = reload(ctx.child)
      refute donor.external_id == ctx.old
      assert RouteNetwork.name(donor) in container(ctx.daemon, donor.external_id).networks
      assert NetnsDaemon.connected?(ctx.daemon, child.external_id)
      assert child.netns_parent_external_id == donor.external_id
    end

    test "move when one of them keeps crashing, and the others have to work", ctx do
      broken =
        app(ctx.tenant, "radarr",
          network_parent_id: ctx.donor.id,
          template: [ports: [%{"internal" => 7878, "role" => "web"}]]
        )

      {:ok, release} = Deployments.reconverge_release(broken)
      assert run(release).status == :running
      NetnsDaemon.stop_container(ctx.daemon, reload(broken).external_id)
      {:ok, _} = Deployments.update_deployment(reload(broken), %{status: :failed})
      NetnsDaemon.put_on_network(ctx.daemon, ctx.old, Infrastructure.internal_network())
      stage(ctx.daemon, ["radarr.example.com"])
      NetnsDaemon.plan(ctx.daemon, broken.id, %{exits_after_ms: 0})

      release = move(ctx.donor)
      assert release.status == :running
      assert %{reason_message: note} = step(release, :record_routes)
      assert note =~ broken.app_template.name
      assert note =~ "radarr.example.com"

      donor = reload(ctx.donor)
      assert RouteNetwork.name(donor) in container(ctx.daemon, donor.external_id).networks
      assert reload(broken).netns_parent_external_id == donor.external_id
      assert reload(broken).status != :running
      assert %{status: :running} = reload(ctx.child)
    end

    test "are refused together while they move", ctx do
      sibling = app(ctx.tenant, "radarr", network_parent_id: ctx.donor.id, status: :stopped)
      sibling |> Deployment.stop_changeset(:operator) |> Repo.update!()
      advance()
      members = [ctx.donor, ctx.child, sibling]

      for member <- members, ask <- [:start_deployment, :stop_deployment, :reconverge_release] do
        assert {:error, {:moving_to_own_network, _id}} =
                 apply(Deployments, ask, [reload(member)])
      end

      assert run(planned(ctx.donor)).status == :running
    end

    test "both come back when the child's route does not answer", ctx do
      breaks_when_moved(ctx.daemon, ctx.donor, ["sonarr.example.com"])
      old_child = reload(ctx.child).external_id

      assert move(ctx.donor).status == :rolled_back

      assert reload(ctx.donor).external_id == ctx.old
      assert reload(ctx.child).external_id == old_child
      assert NetnsDaemon.connected?(ctx.daemon, old_child)
    end
  end

  # What HIAB deployed up to v0.0.10 for an app whose access was its space: on the shared
  # network, with no Traefik label.
  describe "an app on the shared network without a route" do
    setup ctx do
      db = app(ctx.tenant, "postgres", domain: nil, template: [exposure_mode: :service])
      %{db: db, old: shared_without_route(ctx.daemon, db)}
    end

    defp shared_without_route(daemon, deployment) do
      {:ok, release} = Deployments.reconverge_release(deployment)
      run(release)
      id = reload(deployment).external_id
      NetnsDaemon.set_networks(daemon, id, [Infrastructure.internal_network()])
      {:ok, _} = Deployments.update_deployment(reload(deployment), %{status: :running})
      id
    end

    test "is moved off it, onto its space's network alone", ctx do
      assert listed(:waiting) == [ctx.db.id]
      release = move(ctx.db)

      assert release.status == :running
      assert step(release, :verify_route).status == :skipped
      moved = container(ctx.daemon, reload(ctx.db).external_id)
      refute moved.id == ctx.old
      assert moved.networks == ["homelab_tenant_media"]
      assert reload(ctx.db).status == :running
      assert {listed(:waiting), listed(:moved)} == {[], [ctx.db.id]}

      advance()
      assert planned(ctx.db) == nil
    end

    test "goes before the apps that have one, and needs no Traefik for it", ctx do
      wiki = app(ctx.tenant, "wiki")
      deployed_before(ctx.daemon, wiki)
      TraefikAccessStub.stage(%{ready: fn -> {:error, :traefik_not_running} end})

      assert {:ok, %{blocked: nil}} = RouteMove.status()
      assert move(ctx.db).status == :running

      advance()
      assert planned(wiki) == nil
      assert {:ok, %{blocked: blocked}} = RouteMove.status()
      assert blocked =~ "homelab-traefik"

      stage(ctx.daemon)
      assert move(wiki).status == :running
    end

    test "is listed with the reason when its move fails, until it is deployed", ctx do
      NetnsDaemon.plan(ctx.daemon, ctx.db.id, %{exits_after_ms: 0})

      assert move(ctx.db).status == :rolled_back
      assert reload(ctx.db).external_id == ctx.old
      assert {:ok, %{failed: [%{reason: reason}]}} = RouteMove.status()
      assert reason =~ "exited"

      {:ok, release} = Deployments.reconverge_release(reload(ctx.db))
      assert run(release).status == :running
      assert listed(:failed) == []
    end
  end

  test "nothing is moved while Docker does not say what is on the shared network", ctx do
    app = app(ctx.tenant, "gitea")
    deployed_before(ctx.daemon, app)
    {:ok, services} = DockerEngine.list_services()
    stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, :econnrefused} end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        RouteMove.advance(Map.new(services, &{&1.id, &1}), MapSet.new())
      end)

    assert log =~ "homelab-iab-internal"
    assert planned(app) == nil
  end

  describe "an app that is not moved" do
    test "one the operator stopped", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      {:ok, _} = Deployments.stop_deployment(reload(app))

      advance()

      assert planned(app) == nil
      for group <- [:waiting, :failed, :moving], do: assert(listed(group) == [])
    end

    # The reconciler reads the apps and then plans the move.
    test "one the operator stops just before its move is planned", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      read_before = reload(app)
      {:ok, _} = Deployments.stop_deployment(read_before)

      assert Deployments.plan_route_move(read_before) ==
               {:error, {:stopped_by_operator, app.id}}

      assert planned(app) == nil
    end

    for ask <- [:stop_deployment, :restart_deployment, :destroy_deployment] do
      test "one in the middle of a #{ask}", ctx do
        app = app(ctx.tenant, "gitea")
        deployed_before(ctx.daemon, app)
        test_pid = self()

        # Docker is stopping the container when the reconciler makes its pass.
        NetnsDaemon.on_stop(ctx.daemon, app.id, fn ->
          advance()
          send(test_pid, {:planned, planned(app)})
        end)

        assert {:ok, _} = apply(Deployments, unquote(ask), [reload(app)])
        assert_received {:planned, nil}
        refute OperatorAction.running?(app.id)
      end
    end

    test "one marked as stopped by the operator when its container is to be set aside", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      advance()
      step = Enum.find(planned(app).steps, &(&1.type == :set_aside_stack))
      app |> reload() |> Deployment.stop_changeset(:operator) |> Repo.update!()

      assert SetAsideStack.run(step, %{}) == {:error, {:stopped_by_operator, app.id}}
    end

    test "one that is down, one a release holds, and one on its network already", ctx do
      down = app(ctx.tenant, "gitea")
      held = app(ctx.tenant, "wiki")
      done = app(ctx.tenant, "blog")
      for app <- [down, held], do: deployed_before(ctx.daemon, app)
      {:ok, release} = Deployments.reconverge_release(done)
      run(release)
      {:ok, _} = Deployments.update_deployment(reload(done), %{status: :running})
      goes_down(ctx.daemon, down)

      advance([held.id])

      for app <- [down, held, done], do: assert(planned(app) == nil)
      assert {listed(:waiting), listed(:down)} == {[held.id], [down.id]}
    end
  end

  # The container exits, and the reconciler records it.
  defp goes_down(daemon, app, status \\ :stopped) do
    NetnsDaemon.stop_container(daemon, reload(app).external_id)
    {:ok, _} = Deployments.update_deployment(reload(app), %{status: status})
  end

  defp reason(group, app) do
    {:ok, status} = RouteMove.status()
    Enum.find(Map.fetch!(status, group), &(&1.deployment.id == app.id)).reason
  end

  describe "what an app that is not moved by itself waits for" do
    setup ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      %{app: app}
    end

    test "is its turn, while it runs", ctx do
      assert reason(:waiting, ctx.app) == "It moves by itself when its turn comes."
    end

    for status <- [:stopped, :failed] do
      test "is a Start, for one that is #{status}, which moves it", ctx do
        goes_down(ctx.daemon, ctx.app, unquote(status))
        reason = reason(:down, ctx.app)
        assert reason =~ "Press Start"
        refute reason =~ "by itself"

        {:ok, start} = Deployments.start_deployment(reload(ctx.app))
        assert run(start).status == :running
        assert RouteNetwork.name(ctx.app) in networks_of(ctx, ctx.app)
        assert listed(:down) == []
      end
    end

    test "is a Start, for one whose last deploy failed with its container running", ctx do
      NetnsDaemon.plan(ctx.daemon, ctx.app.id, %{exits_after_ms: 0})
      {:ok, release} = Deployments.reconverge_release(reload(ctx.app))
      assert run(release).status == :rolled_back
      {:ok, _} = Deployments.update_deployment(reload(ctx.app), %{status: :failed})

      reason = reason(:deploy_failed, ctx.app)
      assert reason =~ "Its last deploy failed."
      assert reason =~ "Press Start"
    end

    test "is that Docker starts it again, for one that has just exited", ctx do
      {:ok, services} = DockerEngine.list_services()
      restarting = Map.new(services, &{&1.id, %{&1 | state: :restarting}})

      RouteMove.advance(restarting, MapSet.new())
      assert planned(ctx.app) == nil

      advance()
      assert planned(ctx.app)
    end

    test "is to stay up, for one that crashed and that Docker started again", ctx do
      {:ok, _} =
        Deployments.update_deployment(reload(ctx.app), %{
          status: :failed,
          error_message: "Container exited with code 1"
        })

      reason = reason(:crashed, ctx.app)
      assert reason =~ "It stopped after it was deployed (Container exited with code 1)."
      assert reason =~ "It moves by itself once it has stayed up"
      assert reason =~ "Press Start"
      refute reason =~ "deploy failed"
    end

    test "is nothing while a deploy has it in hand", ctx do
      goes_down(ctx.daemon, ctx.app)
      {:ok, release} = Deployments.start_deployment(reload(ctx.app))

      assert reason(:deploying, ctx.app) == "It is being deployed, and that moves it too."
      assert listed(:down) == []
      assert run(release).status == :running
      assert listed(:deploying) == []
    end

    test "is becoming healthy, and then it moves", ctx do
      {:ok, _} = Deployments.update_deployment(reload(ctx.app), %{status: :deploying})
      assert reason(:starting, ctx.app) =~ "once it is"

      {:ok, services} = DockerEngine.list_services()
      unhealthy = Enum.map(services, &%{&1 | health: :unhealthy})
      stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, unhealthy} end)
      StackDaemon.put_env(:orchestrator, Homelab.Mocks.Orchestrator)
      assert reason(:unhealthy, ctx.app) =~ "once it is healthy"

      StackDaemon.put_env(:orchestrator, DockerEngine)
      advance()
      assert planned(ctx.app) == nil

      {:ok, _} = Deployments.update_deployment(reload(ctx.app), %{status: :running})
      assert move(ctx.app).status == :running
    end

    test "is still said with why its move failed, once someone asked for it again", ctx do
      breaks_when_moved(ctx.daemon, ctx.app, ["gitea.example.com"])
      move(ctx.app)
      goes_down(ctx.daemon, ctx.app)
      assert listed(:failed) == [ctx.app.id]

      assert :ok = RouteMove.retry_failed()
      reason = reason(:down, ctx.app)
      assert reason =~ "Press Start"
      assert reason =~ "Its last move failed: Traefik gets no answer from gitea.example.com"
      assert listed(:waiting) == []
    end

    test "is said for one whose previous container is gone", ctx do
      breaks_when_moved(ctx.daemon, ctx.app, ["gitea.example.com"])
      move(ctx.app)
      :ok = DockerEngine.undeploy(reload(ctx.app).external_id)
      {:ok, _} = Deployments.update_deployment(reload(ctx.app), %{status: :failed})

      assert listed(:failed) == [ctx.app.id]
      assert :ok = RouteMove.retry_failed()
      assert reason(:down, ctx.app) =~ "Its last move failed: "
    end
  end

  defp networks_of(ctx, app), do: container(ctx.daemon, reload(app).external_id).networks

  describe "an app that names one in another space" do
    setup do
      %{home: insert(:tenant, slug: "home", name: "Home")}
    end

    defp naming(tenant, slug, value, attrs \\ []) do
      app(tenant, slug, [template: [name: slug, default_env: %{"UPSTREAM" => value}]] ++ attrs)
    end

    for {order, first} <- [{"after", :named}, {"before", :naming}] do
      test "is not moved, and neither is that one, when it comes #{order} it", ctx do
        make = %{
          named: fn -> app(ctx.tenant, "web", template: [name: "web"]) end,
          naming: fn -> naming(ctx.home, "checker", "http://homelab_media_web:80/") end
        }

        [one, two] = [unquote(first) | [:named, :naming] -- [unquote(first)]]
        apps = Enum.map([one, two], &{&1, make[&1].()})
        [named, naming] = [apps[:named], apps[:naming]]
        free = app(ctx.home, "blog")
        for app <- [named, naming, free], do: deployed_before(ctx.daemon, app)

        assert move(free).status == :running
        advance()

        for app <- [named, naming], do: assert(planned(app) == nil)
        assert Enum.sort(listed(:held)) == Enum.sort([named.id, naming.id])
        assert listed(:waiting) == []

        assert reason(:held, naming) =~
                 "Its settings name web in #{ctx.tenant.name} (homelab_media_web)."

        assert reason(:held, named) =~
                 "The settings of checker in Home name it (homelab_media_web)."

        for app <- [named, naming] do
          reason = reason(:held, app)
          assert reason =~ "That name stops working once either app has moved."
          assert reason =~ "Use the public address of web (web.example.com)"
          assert reason =~ "HIAB does not move it by itself"
        end
      end
    end

    test "moves once its settings name it no more, and that one after it", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)

      :ok = Environment.apply(naming, [{:put, "UPSTREAM", "https://web.example.com", []}])

      # Its container still runs with the name.
      assert {listed(:held), listed(:waiting)} == {[named.id], [naming.id]}
      assert move(naming).status == :running
      assert move(named).status == :running
    end

    test "can be deployed by hand, and then keeps nothing back", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)

      {:ok, release} = Deployments.reconverge_release(reload(naming))
      assert run(release).status == :running
      assert {listed(:held), listed(:waiting)} == {[], [named.id]}
      assert move(named).status == :running
    end

    test "still waits once that one was deployed by hand", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)

      {:ok, release} = Deployments.reconverge_release(reload(named))
      assert run(release).status == :running
      advance()
      assert planned(naming) == nil
      assert listed(:held) == [naming.id]
    end

    test "is told what to change before it is started, once it is down", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)
      goes_down(ctx.daemon, naming)

      assert reason(:down, naming) =~ "(homelab_media_web)"
      assert reason(:down, naming) =~ "Change that first, then press Start"
      assert reason(:down, naming) =~ "where that name does not work"
      assert reason(:held, named) =~ "That name does not work at the moment."
      refute reason(:held, named) =~ "stops working"
    end

    test "the one it names is told what its Start takes away, once that is down", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)
      goes_down(ctx.daemon, named)

      assert reason(:down, named) =~ "Change that first, then press Start"
      assert reason(:down, named) =~ "that name stops working for checker"
      assert listed(:held) == [naming.id]

      {:ok, start} = Deployments.start_deployment(reload(named))
      assert run(start).status == :running
      assert reason(:held, naming) =~ "That name does not work at the moment."
    end

    test "is told how that one gets a public address when it has none", ctx do
      named =
        app(ctx.tenant, "db", domain: nil, template: [name: "DB", exposure_mode: :service])

      naming = naming(ctx.home, "checker", "postgres://db_user@homelab_media_db:5432/x")
      deployed_before(ctx.daemon, naming)
      shared_without_route(ctx.daemon, named)

      for app <- [named, naming] do
        reason = reason(:held, app)
        assert reason =~ "DB has no public address yet"
        assert reason =~ "TCP route"
      end

      advance()
      for app <- [named, naming], do: assert(planned(app) == nil)
    end

    test "still waits once that one was deleted", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "http://homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)
      assert {:ok, _} = Deployments.destroy_deployment(reload(named))

      advance()
      assert planned(naming) == nil
      assert reason(:held, naming) =~ "is not there any more"
    end

    # The names of the setting are those of the app behind the VPN container, whose settings
    # are the ones to change.
    test "is found by what an app behind it names", ctx do
      named = app(ctx.tenant, "web")
      deployed_before(ctx.daemon, named)

      vpn =
        app(ctx.home, "vpn", domain: nil, template: [netns_donor_kind: "gluetun", ports: []])

      behind = naming(ctx.home, "sonarr", "homelab_media_web", network_parent_id: vpn.id)
      {:ok, release} = Deployments.redeploy_netns_stack(vpn)
      assert run(release).status == :running

      NetnsDaemon.put_on_network(
        ctx.daemon,
        reload(vpn).external_id,
        Infrastructure.internal_network()
      )

      for app <- [vpn, behind],
          do: {:ok, _} = Deployments.update_deployment(reload(app), %{status: :running})

      advance()
      for app <- [vpn, named], do: assert(planned(app) == nil)
      assert reason(:held, vpn) =~ "The settings of sonarr, which runs behind it, name"
      assert reason(:held, named) =~ "The settings of sonarr in Home name it"
    end

    test "says why when it is deployed by hand and does not come up", ctx do
      named = app(ctx.tenant, "web", template: [name: "Web"])
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)
      NetnsDaemon.plan(ctx.daemon, naming.id, %{exits_after_ms: 0})

      {:ok, release} = Deployments.start_deployment(reload(naming))
      release = run(release)
      assert release.status == :rolled_back

      for text <- [release.error_message | notices()] do
        assert text =~ "checker did not come up: its new container exited with code 1."
        assert text =~ "Its settings name Web in #{ctx.tenant.name} (homelab_media_web)."
        assert text =~ "Use the public address of Web (web.example.com)"
        assert text =~ "change that first, then press Start"
        refute text =~ "{:"
      end

      assert length(notices()) == 1

      # The previous container is back, with the shared network, and holds the other one.
      assert Infrastructure.internal_network() in networks_of(ctx, naming)
      advance()
      assert planned(named) == nil
    end

    # What becomes of the app that names the other one, on the shared network or off it. Only
    # one that works on a network of its own lets the other one go.
    defp becomes(_ctx, app, :stopped_by_operator), do: {:ok, _} = Deployments.stop_deployment(app)
    defp becomes(ctx, app, :exited), do: goes_down(ctx.daemon, app)
    defp becomes(ctx, app, :crashed), do: goes_down(ctx.daemon, app, :failed)

    defp becomes(_ctx, app, :without_container) do
      :ok = DockerEngine.undeploy(app.external_id)
      {:ok, _} = Deployments.update_deployment(app, %{external_id: nil, status: :failed})
    end

    defp becomes(_ctx, app, status),
      do: {:ok, _} = Deployments.update_deployment(app, %{status: status})

    for state <- [
          :stopped_by_operator,
          :exited,
          :crashed,
          :deploying,
          :removing,
          :without_container
        ],
        attached? <- [true, false] do
      where = if attached?, do: "", else: " and off the shared network"

      test "keeps that one where it is while it is #{state}#{where}", ctx do
        named = app(ctx.tenant, "web")
        naming = naming(ctx.home, "checker", "homelab_media_web")
        for app <- [named, naming], do: deployed_before(ctx.daemon, app)

        unless unquote(attached?) do
          id = reload(naming).external_id
          NetnsDaemon.set_networks(ctx.daemon, id, ["homelab_tenant_home"])
        end

        becomes(ctx, reload(naming), unquote(state))

        advance()
        assert planned(named) == nil
        assert listed(:held) == [named.id]
        assert reason(:held, named) =~ "(homelab_media_web)"
      end
    end

    test "keeps that one while it runs off the shared network, still labelled for it", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)
      id = reload(naming).external_id
      NetnsDaemon.set_networks(ctx.daemon, id, ["homelab_tenant_home"])

      advance()
      assert planned(named) == nil
      assert listed(:held) == [named.id, naming.id]
    end

    test "keeps that one while it does not work on the network it moved to", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)
      {:ok, release} = Deployments.reconverge_release(reload(naming))
      assert run(release).status == :running
      goes_down(ctx.daemon, naming, :failed)

      advance()
      assert planned(named) == nil
      assert listed(:held) == [named.id]
    end

    # The other way round: what becomes of the app that is named, on the shared network or off
    # it.
    for state <- [
          :stopped_by_operator,
          :exited,
          :crashed,
          :deploying,
          :removing,
          :without_container
        ],
        attached? <- [true, false] do
      where = if attached?, do: "", else: " and off the shared network"

      test "stays where it is while that one is #{state}#{where}", ctx do
        named = app(ctx.tenant, "web")
        naming = naming(ctx.home, "checker", "homelab_media_web")
        for app <- [named, naming], do: deployed_before(ctx.daemon, app)

        unless unquote(attached?) do
          id = reload(named).external_id
          NetnsDaemon.set_networks(ctx.daemon, id, ["homelab_tenant_media"])
        end

        becomes(ctx, reload(named), unquote(state))

        advance()
        assert {planned(named), planned(naming)} == {nil, nil}
        assert listed(:held) == [naming.id]
        assert reason(:held, naming) =~ "(homelab_media_web)"
        assert reason(:held, naming) =~ "That name does not work at the moment."
      end
    end

    test "lets that one go once it is deleted", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)
      assert {:ok, _} = Deployments.destroy_deployment(reload(naming))
      assert move(named).status == :running
    end

    test "is no pair when both are in one space", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.tenant, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)

      assert move(named).status == :running
      assert move(naming).status == :running
    end

    test "is not moved while Docker does not say which names there are", ctx do
      app = app(ctx.tenant, "web")
      id = deployed_before(ctx.daemon, app)
      {:ok, services} = DockerEngine.list_services()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/" <> ^id <> "/json", _opts -> {:error, :timeout}
        "/services", _opts -> {:ok, []}
        "/containers/json" <> _, _opts -> {:ok, [%{"Id" => id, "Names" => ["/web"]}]}
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          RouteMove.advance(Map.new(services, &{&1.id, &1}), MapSet.new())
        end)

      assert log =~ "which names the apps have"
      assert planned(app) == nil
    end
  end

  # A release makes the container anew, on the networks HIAB gives the app and no other.
  describe "an app on a network that a move would drop" do
    setup ctx do
      app = app(ctx.tenant, "gitea")
      %{app: app, old: deployed_before(ctx.daemon, app)}
    end

    defp attach(daemon, app, network) do
      networks = container(daemon, reload(app).external_id).networks
      NetnsDaemon.set_networks(daemon, reload(app).external_id, networks ++ [network])
    end

    defp change_slug(tenant, slug), do: {:ok, _} = Tenants.update_tenant(tenant, %{slug: slug})

    test "is not moved by itself, and says which network that is", ctx do
      attach(ctx.daemon, ctx.app, "printer_vlan")

      advance()
      assert planned(ctx.app) == nil
      reason = reason(:held, ctx.app)
      assert reason =~ "Its container is on the network printer_vlan too."
      assert reason =~ "a move drops that"
      assert reason =~ "HIAB does not move it by itself while it is there."

      goes_down(ctx.daemon, ctx.app)
      assert reason(:down, ctx.app) =~ "printer_vlan"
      assert reason(:down, ctx.app) =~ "press Start"
    end

    test "is moved once it is off that network", ctx do
      attach(ctx.daemon, ctx.app, "printer_vlan")
      advance()
      assert planned(ctx.app) == nil

      NetnsDaemon.put_on_network(ctx.daemon, ctx.old, Infrastructure.internal_network())
      networks = container(ctx.daemon, ctx.old).networks -- ["printer_vlan"]
      NetnsDaemon.set_networks(ctx.daemon, ctx.old, networks)
      assert move(ctx.app).status == :running
    end

    # The other apps of the space are on the old network, and reach it there.
    test "is not moved either when that is its space's, under the slug it had", ctx do
      change_slug(ctx.tenant, "films")

      advance()
      assert planned(ctx.app) == nil
      assert reason(:held, ctx.app) =~ "on the network homelab_tenant_media too"
    end

    test "is moved by a deploy, which leaves one container of it", ctx do
      change_slug(ctx.tenant, "films")

      {:ok, release} = Deployments.reconverge_release(reload(ctx.app))
      assert run(release).status == :running

      assert [%{name: "homelab_films_gitea", state: "running"} = moved] =
               NetnsDaemon.containers(ctx.daemon)

      assert Enum.sort(moved.networks) ==
               Enum.sort([RouteNetwork.name(ctx.app), "homelab_tenant_films"])

      assert NetnsDaemon.overlap(ctx.daemon) == []
    end

    test "has one container when its move fails after the slug was changed", ctx do
      before = container(ctx.daemon, ctx.old)
      advance()
      change_slug(ctx.tenant, "films")
      breaks_when_moved(ctx.daemon, ctx.app, ["gitea.example.com"])

      assert run(planned(ctx.app)).status == :rolled_back
      assert NetnsDaemon.containers(ctx.daemon) == [before]
      assert NetnsDaemon.overlap(ctx.daemon) == []
    end
  end

  # HIAB and its own containers are on the shared network and belong to no app.
  describe "an app that names HIAB or a container of its own" do
    defp own_containers(daemon, networks \\ []) do
      StackDaemon.in_container(true)
      shared = [Infrastructure.internal_network() | networks]
      NetnsDaemon.put_container(daemon, "a1b2c3d4e5f60a1b", "homelab", shared)
      NetnsDaemon.put_container(daemon, "d1", "homelab-iab-postgres", shared)
      NetnsDaemon.put_container(daemon, "d2", "homelab-traefik", shared)
      NetnsDaemon.put_container(daemon, "d3", "printer-bridge", shared)
    end

    for {what, value, says, instead} <- [
          {"HIAB", "http://homelab:4000/api", "Its settings name HIAB itself (homelab).",
           "Use the public address of HIAB"},
          {"HIAB's database", "postgres://homelab-iab-postgres/x",
           "Its settings name homelab-iab-postgres, a container on HIAB's network that no app " <>
             "of HIAB's made.", "Take that name out"},
          {"a container the operator put there", "http://printer-bridge:631",
           "Its settings name printer-bridge, a container on HIAB's network that no app of " <>
             "HIAB's made.", "Take that name out"}
        ] do
      test "is not moved: #{what}", ctx do
        own_containers(ctx.daemon)
        value = unquote(value)
        naming = app(ctx.tenant, "bot", template: [default_env: %{"API" => value}])
        deployed_before(ctx.daemon, naming)

        advance()
        assert planned(naming) == nil
        reason = reason(:held, naming)
        assert reason =~ unquote(says)
        assert reason =~ "That name stops working once the app has moved."
        assert reason =~ unquote(instead)

        goes_down(ctx.daemon, naming)
        assert reason(:down, naming) =~ unquote(says)
        assert reason(:down, naming) =~ "Change that first, then press Start"
      end
    end

    test "is moved when the container is on the network of its space too", ctx do
      own_containers(ctx.daemon, ["homelab_tenant_media"])
      value = "http://homelab:4000 homelab-iab-postgres"
      naming = app(ctx.tenant, "bot", template: [default_env: %{"API" => value}])
      deployed_before(ctx.daemon, naming)
      assert move(naming).status == :running
    end

    # `homelab` is also what people call the machine, and Traefik is on every route network.
    test "is moved when the name is only a word, or is Traefik's", ctx do
      own_containers(ctx.daemon)
      env = %{"TITLE" => "homelab", "PROXY" => "http://homelab-traefik:8080"}
      naming = app(ctx.tenant, "bot", template: [default_env: env])
      deployed_before(ctx.daemon, naming)
      assert move(naming).status == :running
    end
  end

  # The name is in a file in a volume, which HIAB does not see.
  describe "an app that needs one in another space without HIAB knowing" do
    setup ctx do
      home = insert(:tenant, slug: "home", name: "Home")
      naming = app(home, "checker", template: [name: "Checker"])
      named = app(ctx.tenant, "web", template: [name: "Web"])
      for app <- [naming, named], do: deployed_before(ctx.daemon, app)
      %{naming: naming, named: named}
    end

    test "is told so once its move failed, and nothing about apps that moved since", ctx do
      NetnsDaemon.plan(ctx.daemon, ctx.naming.id, %{exits_after_ms: 0})
      release = move(ctx.naming)
      assert release.status == :rolled_back

      failed = reason(:failed, ctx.naming)
      assert failed =~ "Checker did not come up: its new container exited with code 1."
      assert failed =~ "If it needs an app in another space"
      refute failed =~ "{:"
      assert [notice] = notices()
      assert notice =~ "was up when HIAB stopped watching it"
      assert notice =~ "If it needs an app in another space"

      assert move(ctx.named).status == :running
      assert reason(:failed, ctx.naming) == failed

      goes_down(ctx.daemon, ctx.naming)
      assert reason(:failed, ctx.naming) == failed <> " It is not running now."
    end

    # Its settings were changed after its move failed, so nothing kept the other one back.
    test "is told which of the apps its settings name have moved since", ctx do
      other = app(ctx.tenant, "wiki", template: [name: "Wiki"])
      deployed_before(ctx.daemon, other)
      NetnsDaemon.plan(ctx.daemon, ctx.naming.id, %{exits_after_ms: 0})
      move(ctx.naming)
      for app <- [ctx.named, other], do: assert(move(app).status == :running)
      :ok = Environment.apply(ctx.naming, [{:put, "UPSTREAM", "homelab_media_web", []}])

      failed = reason(:failed, ctx.naming)
      assert failed =~ "An app that its settings name has moved: Web in #{ctx.tenant.name}."
      assert failed =~ "Change that before you press Move again."
      refute failed =~ "Wiki"
    end

    test "is told so when it keeps exiting later on, from when the other one moved", ctx do
      stays_behind(ctx.daemon, ctx.naming)
      assert RouteMoveFailure.crashed(reload(ctx.naming)) == nil
      assert move(ctx.named).status == :running

      assert RouteMoveFailure.crashed(reload(ctx.naming)) =~
               "if a file that HIAB does not see has such a name in it"

      :ok = Environment.apply(ctx.naming, [{:put, "UPSTREAM", "homelab_media_web", []}])

      assert RouteMoveFailure.crashed(reload(ctx.naming)) =~
               "An app that its settings name has moved: Web in #{ctx.tenant.name}."
    end

    test "is not told so for an app of its own space, or on a network of its own", ctx do
      neighbour = app(ctx.tenant, "wiki")
      deployed_before(ctx.daemon, neighbour)
      stays_behind(ctx.daemon, ctx.naming)
      assert move(ctx.named).status == :running
      assert RouteMoveFailure.crashed(reload(neighbour)) == nil

      {:ok, release} = Deployments.redeploy(reload(ctx.naming))
      assert run(release).status == :running
      assert RouteMoveFailure.crashed(reload(ctx.naming)) == nil
      assert RouteMoveFailure.crashed(reload(neighbour)) =~ "another space"
    end

    # Its move fails, and it runs on its previous container.
    defp stays_behind(daemon, app) do
      NetnsDaemon.plan(daemon, app.id, %{exits_after_ms: 0})
      assert move(app).status == :rolled_back
    end

    test "is told nothing of the sort when its move failed before it was started", ctx do
      advance()
      release = planned(ctx.naming)
      {:ok, _} = Releases.transition_release(release, :failed, [:planning], error: "No image.")
      assert move(ctx.named).status == :running
      :ok = Environment.apply(ctx.naming, [{:put, "UPSTREAM", "homelab_media_web", []}])
      assert reason(:failed, ctx.naming) == "No image."
    end
  end

  # An app that exits when it is started again, on its old container too.
  describe "a failed move whose previous container does not stay up" do
    defp needs_what_moved(daemon, app) do
      old = reload(app).external_id

      NetnsDaemon.on_create(daemon, app.id, fn ->
        NetnsDaemon.replan(daemon, old, %{exits_after_ms: 0})
      end)

      NetnsDaemon.plan(daemon, app.id, %{exits_after_ms: 0})
    end

    defp notices, do: for(%{body: body} <- Repo.all(Notification), do: body)

    setup do
      %{home: insert(:tenant, slug: "home", name: "Home")}
    end

    # The settings get the name while the move is under way: with it there before, the app
    # is not moved.
    for {says, value} <- [
          {"names the app of another space its settings name", "http://homelab_home_web"},
          {"names no other app when its settings name none", nil}
        ] do
      test "says the app is down, and #{says}", ctx do
        moved = app(ctx.home, "web", template: [name: "Web"])
        beside = app(ctx.tenant, "wiki", template: [name: "Wiki"])
        app = app(ctx.tenant, "gitea", template: [name: "Gitea"])
        for app <- [moved, beside, app], do: deployed_before(ctx.daemon, app)
        for app <- [moved, beside], do: assert(move(app).status == :running)
        needs_what_moved(ctx.daemon, app)
        advance()

        if value = unquote(value),
          do: :ok = Environment.apply(app, [{:put, "UPSTREAM", value, []}])

        release = run(planned(app))
        assert release.status == :rolled_back
        assert container(ctx.daemon, reload(app).external_id).state == "exited"

        assert release.error_message =~ "Gitea is down now."

        assert release.error_message =~ "its settings name has moved: Web in Home." ==
                 (unquote(value) != nil)

        refute release.error_message =~ "Wiki"
        assert release.error_message =~ "public address"
        assert release.error_message =~ "The move failed with: "
        assert notices() == [release.error_message]
      end
    end

    test "says the same on the list as in the notification", ctx do
      app = app(ctx.tenant, "gitea", template: [name: "Gitea"])
      deployed_before(ctx.daemon, app)
      needs_what_moved(ctx.daemon, app)

      release = move(app)
      assert release.error_message =~ "The move failed with: "
      assert notices() == [release.error_message]
      assert reason(:failed, app) == release.error_message
    end

    test "points at the log when no app of another space has moved", ctx do
      app = app(ctx.tenant, "gitea", template: [name: "Gitea"])
      deployed_before(ctx.daemon, app)
      needs_what_moved(ctx.daemon, app)

      release = move(app)
      assert release.error_message =~ "Gitea is down now."
      assert release.error_message =~ "Look in the log"
      refute release.error_message =~ "another space"
    end

    test "says nothing about the previous container of an app that was down before", ctx do
      app = app(ctx.tenant, "gitea", template: [name: "Gitea"])
      deployed_before(ctx.daemon, app)
      NetnsDaemon.stop_container(ctx.daemon, reload(app).external_id)
      NetnsDaemon.plan(ctx.daemon, app.id, %{start: {:error, {:http_error, 500, %{}}}})

      release = move(app)
      assert release.status == :rolled_back
      assert [notice] = notices()
      assert notice =~ "Gitea was not moved"
      refute notice =~ "previous container"
    end

    test "says so when Docker does not answer about it", ctx do
      app = app(ctx.tenant, "gitea", template: [name: "Gitea"])
      old = deployed_before(ctx.daemon, app)
      StackDaemon.put_env(:await_health_stable_ms, 0)
      breaks_when_moved(ctx.daemon, app, ["gitea.example.com"])
      advance()

      silent = :atomics.new(1, [])
      NetnsDaemon.on_start(ctx.daemon, old, fn -> :atomics.put(silent, 1, 1) end)

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        if path == "/containers/#{old}/json" and :atomics.get(silent, 1) == 1,
          do: {:error, :timeout},
          else: NetnsDaemon.get(ctx.daemon, path)
      end)

      release = run(planned(app))
      assert release.error_message == "Traefik gets no answer from gitea.example.com (502)."
      assert [notice] = notices()
      assert notice =~ "could not find out whether its previous container runs"
    end
  end

  test "a failed move says that the previous container runs again when it does", ctx do
    app = app(ctx.tenant, "gitea", template: [name: "Gitea"])
    deployed_before(ctx.daemon, app)
    breaks_when_moved(ctx.daemon, app, ["gitea.example.com"])
    move(app)

    assert [%{title: "Moving Gitea failed", body: body}] = Repo.all(Notification)

    assert body ==
             "Gitea was not moved to a network of its own. Its previous container was started " <>
               "again, and was up when HIAB stopped watching it. " <>
               "The reason: Traefik gets no answer from gitea.example.com (502)."
  end

  describe "what holds every move back" do
    test "the first look at Traefik after HIAB started, which may replace it", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      StackDaemon.put_env(:gateway, Homelab.Gateways.Traefik)
      start_supervised!(GatewayProvisioner)

      advance()
      assert planned(app) == nil
      assert {:ok, %{blocked: "HIAB has just started" <> _}} = RouteMove.status()

      GatewayProvisioner.ensure_now()
      assert {:ok, %{blocked: nil}} = RouteMove.status()
      assert move(app).status == :running
    end

    test "a Traefik that does not run", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      TraefikAccessStub.stage(%{ready: fn -> {:error, :traefik_not_running} end})

      advance()

      assert planned(app) == nil
      assert {:ok, %{blocked: blocked}} = RouteMove.status()
      assert blocked =~ "homelab-traefik"
    end

    # Every move of an app with a route would try the replacement again, which stops Traefik.
    test "a Traefik that has to be replaced and cannot be", ctx do
      db = app(ctx.tenant, "db", domain: nil, template: [exposure_mode: :service])
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      due = fn -> {:error, :due_for_replacement} end
      TraefikAccessStub.stage(%{ready: fn -> :ok end, up_to_date: due})

      docker = %{"message" => "Bind for 0.0.0.0:443 failed: port is already allocated"}
      failure = {:error, {:create_failed, {:http_error, 500, docker}}}
      StackDaemon.put_env(:gateway, Homelab.Gateways.Traefik)
      StackDaemon.put_env(:ingress_proxy_ensurer, fn -> failure end)
      start_supervised!(GatewayProvisioner)
      GatewayProvisioner.ensure_now()

      for _pass <- 1..3, do: advance()
      assert planned(app) == nil
      assert {:ok, %{blocked: blocked}} = RouteMove.status()
      assert blocked =~ "homelab-traefik) has to be replaced first"
      assert blocked =~ "The last try failed: Bind for 0.0.0.0:443 failed"
      refute blocked =~ "{:"

      # One without a route needs no Traefik.
      shared_without_route(ctx.daemon, db)
      advance()
      assert planned(db)
    end
  end

  # As an older version left them: no app has a network of its own.
  describe "without addresses for the networks" do
    setup ctx do
      apps = for slug <- ["gitea", "wiki", "photos"], do: app(ctx.tenant, slug)
      for app <- apps, do: deployed_before(ctx.daemon, app)
      NetnsDaemon.without_route_networks(ctx.daemon)
      KnownRoutes.forget()

      on_exit(fn ->
        KnownRoutes.forget()
        Settings.evict(NetworkRange.setting())
      end)

      Map.put(ctx, :apps, apps)
    end

    # The route appears after the move was planned: otherwise none is.
    defp move_without_addresses(app) do
      advance()
      HostRoutesStub.stage("172.16.0.0/14 via 192.168.1.2 dev eth0")
      release = run(planned(app))
      assert release.status == :rolled_back
      assert release.error_message =~ "172.16.0.0/14 via 192.168.1.2"
    end

    defp a_minute_later(app) do
      long_ago = NaiveDateTime.add(NaiveDateTime.utc_now(:second), -61)

      Repo.update_all(from(r in Release, where: r.deployment_id == ^app.id),
        set: [updated_at: long_ago]
      )
    end

    defp planned_of(apps), do: for(app <- apps, planned(app), do: app.id)

    test "every app waits, none has failed, and the reason is said", ctx do
      [first | _] = ctx.apps
      move_without_addresses(first)
      a_minute_later(first)
      advance()

      assert planned_of(ctx.apps) == []
      assert {:ok, %{failed: [], waiting: [_, _, _], blocked: blocked}} = RouteMove.status()
      assert blocked =~ "172.16.0.0/14 via 192.168.1.2"
    end

    defp range_in_env(range) do
      System.put_env("HOMELAB_NETWORK_RANGE", range)
      on_exit(fn -> System.delete_env("HOMELAB_NETWORK_RANGE") end)
    end

    test "the range of .env is saved before the first move, and its networks are in it", ctx do
      range_in_env("10.60.0.0/16")
      assert move(hd(ctx.apps)).status == :running
      assert Settings.get(NetworkRange.setting()) == "10.60.0.0/16"
      assert [{_name, "10.60.0." <> _}] = Enum.to_list(NetnsDaemon.made_networks(ctx.daemon))
    end

    # An app without a domain needs no addresses, and is otherwise moved without them.
    test "nothing is moved while the range of .env cannot be used, and the variable is named",
         ctx do
      db = app(ctx.tenant, "db", domain: nil, exposure_mode_override: "service")
      shared_without_route(ctx.daemon, db)
      HostRoutesStub.stage("10.60.4.0/24 dev wg0")

      for range <- ["garbage", "10.60.0.0/16"] do
        range_in_env(range)
        for _pass <- 1..2, do: advance()
        assert planned_of([db | ctx.apps]) == []
        assert {:ok, %{failed: [], blocked: blocked}} = RouteMove.status()
        assert blocked =~ "HOMELAB_NETWORK_RANGE cannot be used."
      end

      assert NetnsDaemon.made_networks(ctx.daemon) == %{}

      range_in_env("10.70.0.0/16")
      advance()
      assert planned(db)
    end

    test "another range lets them all move, with nobody asking for it", ctx do
      [first, second, third] = ctx.apps
      move_without_addresses(first)
      assert :ok = NetworkRange.put("172.29.0.0/16")

      # The one that has just failed is not the next.
      for app <- [second, third], do: assert(move(app).status == :running)
      a_minute_later(first)
      assert move(first).status == :running

      assert Enum.sort(listed(:moved)) == Enum.sort(Enum.map(ctx.apps, & &1.id))

      for {_name, subnet} <- NetnsDaemon.made_networks(ctx.daemon),
          do: assert(subnet =~ "172.29.0.")
    end

    test "the others move once the one that failed was moved by a deploy", ctx do
      [first, second, _third] = ctx.apps
      move_without_addresses(first)
      assert :ok = NetworkRange.put("172.29.0.0/16")
      {:ok, release} = Deployments.redeploy(reload(first))
      assert run(release).status == :running

      assert {:ok, %{failed: [], blocked: nil}} = RouteMove.status()
      assert move(second).status == :running
    end

    test "routes that could not be read are read by a later pass, and the moves go on", ctx do
      [first, second, _third] = ctx.apps
      advance()
      fails = fn -> {:error, {:start_failed, :timeout}} end
      HostRoutesStub.stage(fails)
      assert run(planned(first)).status == :rolled_back

      for _pass <- 1..3, do: advance()
      assert planned_of(ctx.apps) == []
      assert {:ok, %{failed: [], blocked: blocked}} = RouteMove.status()
      assert blocked =~ "could not read this host's routes"

      HostRoutesStub.stage("")
      assert move(second).status == :running
      a_minute_later(first)
      assert move(first).status == :running
    end

    # What the message says decides nothing.
    test "a move that failed for something else stays failed, whatever page it names", ctx do
      [first, second, _third] = ctx.apps
      advance()

      {:ok, _} =
        Releases.transition_release(planned(first), :failed, [:planning],
          error: "See #{NetworkRange.doc_url()} and #{Network.address_pools_doc()}"
        )

      assert listed(:failed) == [first.id]
      assert move(second).status == :running
    end

    test "Docker that has none left keeps the others until someone asks, or the app moved", ctx do
      [first, second, third] = ctx.apps
      advance()
      no_address_pool(ctx.daemon)
      assert run(planned(first)).status == :rolled_back

      advance()
      assert planned_of(ctx.apps) == []
      assert {:ok, %{failed: [_], blocked: blocked}} = RouteMove.status()
      assert blocked =~ Network.address_pools_doc()

      NetnsDaemon.stub!(ctx.daemon)
      RouteMove.retry_failed()
      assert move(first).status == :running

      advance()
      no_address_pool(ctx.daemon)
      assert run(planned(second)).status == :rolled_back
      NetnsDaemon.stub!(ctx.daemon)
      {:ok, release} = Deployments.redeploy(reload(second))
      assert run(release).status == :running
      assert move(third).status == :running
    end

    # Docker's own words, which it says of its pools.
    defp no_address_pool(daemon) do
      message = "all predefined address pools have been fully subnetted"

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

        path, _opts ->
          NetnsDaemon.get(daemon, path)
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn "/networks/create", _body, _opts ->
        {:error, {:http_error, 500, %{"message" => message}}}
      end)
    end
  end

  test "the retry is remembered as the newest move release", ctx do
    app = app(ctx.tenant, "gitea")
    deployed_before(ctx.daemon, app)
    release = move(app)

    RouteMove.retry_failed()
    assert Settings.get("route_move_retried_release") == to_string(release.id)
  end
end
