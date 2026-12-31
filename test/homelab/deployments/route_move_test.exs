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
  alias Homelab.Deployments.{ReleaseRunner, Releases, RouteMove, RouteNetwork}
  alias Homelab.Deployments.ReleaseSteps.SetAsideStack
  alias Homelab.Docker.Network
  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.TraefikAccessStub
  alias Homelab.Notifications.Notification
  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Repo
  alias Homelab.Services.Reconciler
  alias Homelab.Settings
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
    stage(daemon)

    %{daemon: daemon, tenant: insert(:tenant, slug: "media")}
  end

  # Traefik running, answering for every route it has a container for, except the hosts in
  # `broken`, which it answers with a 502.
  defp stage(daemon, broken \\ []) do
    TraefikAccessStub.stage(%{
      ready: fn -> :ok end,
      backends: fn _protocol, name -> {:ok, NetnsDaemon.backends(daemon, name)} end,
      hold_open: fn _host -> :ok end,
      reach: fn host ->
        status = if host in broken, do: 502, else: 200
        {:ok, %{url: "https://#{host}/", status: status, served_by: :app, hold_state: nil}}
      end
    })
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
      stage(ctx.daemon, ["gitea.example.com"])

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
      stage(ctx.daemon, ["gitea.example.com"])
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
      stage(ctx.daemon, ["gitea.example.com"])

      assert move(broken).status == :rolled_back
      assert move(fine).status == :running
      assert {listed(:failed), listed(:moved)} == {[broken.id], [fine.id]}
    end

    test "is off the list once any other release moves the app", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      stage(ctx.daemon, ["gitea.example.com"])
      move(app)

      {:ok, release} = Deployments.reconverge_release(reload(app))
      assert run(release).status == :running
      assert listed(:failed) == []
    end
  end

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
      advance()
      release = planned(app)

      NetnsDaemon.on_create(ctx.daemon, app.id, fn -> Process.exit(self(), :kill) end)
      {pid, ref} = spawn_monitor(fn -> ReleaseRunner.run(release.id, owner: "dead") end)
      assert_receive {:DOWN, ^ref, :process, ^pid, _killed}, 5_000

      # The previous container is stopped and set aside. The lease the dead runner held runs
      # out before anything resumes the release.
      Repo.update_all(Homelab.Deployments.Release,
        set: [lease_expires_at: ~U[2020-01-01 00:00:00Z]]
      )

      assert Deployments.held_by_release?(app.id)
      assert [%{id: id}] = Releases.list_resumable_releases()
      assert id == release.id

      assert run(release).status == :running
      assert [%{state: "running", networks: networks}] = NetnsDaemon.containers(ctx.daemon)
      assert RouteNetwork.name(app) in networks
      refute Deployments.held_by_release?(app.id)
    end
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

    test "both come back when the child's route does not answer", ctx do
      stage(ctx.daemon, ["sonarr.example.com"])
      old_child = reload(ctx.child).external_id

      assert move(ctx.donor).status == :rolled_back

      assert reload(ctx.donor).external_id == ctx.old
      assert reload(ctx.child).external_id == old_child
      assert NetnsDaemon.connected?(ctx.daemon, old_child)
    end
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

    test "one the operator stops after its move was planned", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      advance()
      release = planned(app)
      {:ok, _} = Deployments.stop_deployment(reload(app))

      assert run(release).status == :rolled_back
      assert NetnsDaemon.containers(ctx.daemon) == []
      assert %{status: :stopped, stop_reason: :operator} = reload(app)
    end

    # The step before this one found the container, and stopping the app removed it since.
    test "one the operator stops just before its container is set aside", ctx do
      app = app(ctx.tenant, "gitea")
      deployed_before(ctx.daemon, app)
      advance()
      step = Enum.find(planned(app).steps, &(&1.type == :set_aside_stack))
      {:ok, _} = Deployments.stop_deployment(reload(app))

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
      {:ok, _} = Deployments.update_deployment(reload(down), %{status: :failed})

      advance([held.id])

      for app <- [down, held, done], do: assert(planned(app) == nil)
      assert listed(:waiting) == [down.id, held.id]
    end
  end

  describe "what holds every move back" do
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
