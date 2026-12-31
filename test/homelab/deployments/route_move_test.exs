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

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments

  alias Homelab.Deployments.{
    Deployment,
    Environment,
    OperatorAction,
    ReleaseRunner,
    Releases,
    RouteMove,
    RouteNetwork
  }

  alias Homelab.Deployments.ReleaseSteps.SetAsideStack
  alias Homelab.Docker.Network
  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.TraefikAccessStub
  alias Homelab.Notifications.Notification
  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Repo
  alias Homelab.Services.{GatewayProvisioner, Reconciler}
  alias Homelab.Settings
  alias Homelab.StackDaemon
  alias Homelab.Test.NetnsDaemon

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
      {:ok, _} = Deployments.update_deployment(reload(ctx.app), %{status: :failed})
      assert reason(:deploy_failed, ctx.app) =~ "Press Start"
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
          assert reason(:held, app) =~ "Use the public address in place of the name"
          assert reason(:held, app) =~ "put both in one space"
          refute reason(:held, app) =~ "It moves by itself"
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

    test "says so beside being down", ctx do
      named = app(ctx.tenant, "web")
      naming = naming(ctx.home, "checker", "homelab_media_web")
      for app <- [named, naming], do: deployed_before(ctx.daemon, app)
      goes_down(ctx.daemon, naming)

      assert reason(:down, naming) =~ "Press Start"
      assert reason(:down, naming) =~ "(homelab_media_web)"
      assert listed(:held) == [named.id]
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

    test "says the app is down, and names the apps of other spaces that moved before it", ctx do
      home = insert(:tenant, slug: "home", name: "Home")
      moved = app(home, "web", template: [name: "Web"])
      beside = app(ctx.tenant, "wiki", template: [name: "Wiki"])
      app = app(ctx.tenant, "gitea", template: [name: "Gitea"])
      later = app(home, "blog", template: [name: "Blog"])
      for app <- [moved, beside, app, later], do: deployed_before(ctx.daemon, app)
      for app <- [moved, beside], do: assert(move(app).status == :running)
      needs_what_moved(ctx.daemon, app)

      release = move(app)
      assert release.status == :rolled_back
      assert container(ctx.daemon, reload(app).external_id).state == "exited"

      assert release.error_message =~ "Gitea is down now."
      assert release.error_message =~ "These have moved: Web in Home."
      assert release.error_message =~ "public address"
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
             "Gitea was not moved to a network of its own. Its previous container runs again. " <>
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

    test "Docker with no addresses left, until someone asks again", ctx do
      [first, second] = for slug <- ["gitea", "wiki"], do: app(ctx.tenant, slug)
      for app <- [first, second], do: deployed_before(ctx.daemon, app)

      advance()
      release = planned(first)

      {:ok, _} =
        Releases.transition_release(release, :failed, [:planning],
          error: "Docker has no addresses left. How to add more: #{Network.address_pools_doc()}"
        )

      advance()
      assert planned(second) == nil
      assert {:ok, %{blocked: blocked}} = RouteMove.status()
      assert blocked =~ Network.address_pools_doc()

      RouteMove.retry_failed()
      advance()
      assert planned(first)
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
