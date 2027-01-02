defmodule Homelab.Services.ReconcilerClosedRoutesTest do
  @moduledoc """
  For which routes Traefik is told to answer 503: every route that leads to an app without
  the check it is to have, and no route of another app. Each state a container can be in
  beside its app's settings.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory
  import Mox

  alias Homelab.Backups.Hold
  alias Homelab.Deployments
  alias Homelab.Deployments.Releases
  alias Homelab.Deployments.ReleaseSteps.SetAsideStack
  alias Homelab.Docker.Client
  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.TraefikAccessStub
  alias Homelab.Notifications.Notification
  alias Homelab.Orchestrators.{DockerEngine, DockerSwarm}
  alias Homelab.Repo
  alias Homelab.Services.Reconciler
  alias Homelab.Settings
  alias Homelab.StackDaemon
  alias Homelab.Test.{DeployedLabels, NetnsDaemon}

  @moduletag :capture_log

  setup :set_mox_global

  setup do
    StackDaemon.put_env(:orchestrator, DockerEngine)
    StackDaemon.put_env(:docker_client, Homelab.Mocks.DockerClient)
    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)
    traefik = Infrastructure.traefik_container()
    NetnsDaemon.put_container(daemon, "traefik", traefik, [Infrastructure.internal_network()])
    start_supervised!({Reconciler, interval: :manual})
    {:ok, _} = Settings.set("forward_auth_address", "http://authelia:9091/api/verify")

    %{daemon: daemon, tenant: insert(:tenant, slug: "media")}
  end

  defp app!(ctx, slug, mode, attrs \\ []) do
    {port, attrs} = Keyword.pop(attrs, :port, 80)
    ports = [%{"internal" => port}]

    insert(
      :deployment,
      Keyword.merge(
        [
          tenant: ctx.tenant,
          app_template: insert(:app_template, slug: slug, health_check: %{}, ports: ports),
          exposure_mode_override: mode,
          domain: "#{slug}.example.com",
          status: :running,
          external_id: "c-#{slug}"
        ],
        attrs
      )
    )
  end

  # The container `id` as a deploy of `app` makes it now.
  defp run!(ctx, app, id \\ nil) do
    id = id || app.external_id
    NetnsDaemon.put_container(ctx.daemon, id, id, ["homelab_tenant_media"])
    NetnsDaemon.put_labels(ctx.daemon, id, DeployedLabels.of(app))
  end

  # As every release up to v0.1.0-rc.7 wrote them, which did not say whose a router is.
  defp before_owners!(ctx, app, without \\ []) do
    labels =
      app
      |> DeployedLabels.of()
      |> Map.reject(fn {key, _} -> String.starts_with?(key, "homelab-router.") end)
      |> Map.drop(without)

    NetnsDaemon.put_labels(ctx.daemon, app.external_id, labels)
  end

  defp save!(app, attrs) do
    {:ok, app} = app.id |> Deployments.get_deployment!() |> Deployments.update_deployment(attrs)
    app
  end

  defp file(ctx),
    do: NetnsDaemon.file(ctx.daemon, Infrastructure.traefik_container(), "/dynamic/closed.yml")

  # The rules that are closed now, and those another app keeps beside one.
  defp rules(ctx, name) do
    for [_, rule] <- Regex.scan(~r/hiab-#{name}-\d+:\n      rule: (.+)\n/, file(ctx) || ""),
        do: Jason.decode!(rule)
  end

  defp closed(ctx), do: Enum.sort(rules(ctx, "closed"))

  defp closed_after_pass(ctx) do
    :ok = Reconciler.sync_now()
    closed(ctx)
  end

  defp host(slug), do: "Host(`#{slug}.example.com`)"

  # The container was deployed with the one access mode, and the other is saved since.
  test "the container lacks the check that is saved, whoever wrote its labels and whether a release has it",
       ctx do
    states =
      for deployed <- ~w(public sso_protected private),
          saved <- ~w(public sso_protected private service),
          owners? <- [true, false],
          release? <- [true, false],
          do: {deployed, saved, owners?, release?}

    closed =
      for {{deployed, saved, owners?, release?}, index} <- Enum.with_index(states) do
        slug = "app#{index}"
        app = app!(ctx, slug, deployed)
        run!(ctx, app)
        if not owners?, do: before_owners!(ctx, app)
        app = save!(app, %{exposure_mode_override: saved})
        if release?, do: {:ok, _} = Releases.plan_release(app, [%{type: :app_container}])

        if saved != "public" and saved != deployed, do: host(slug)
      end

    assert closed_after_pass(ctx) == closed |> Enum.reject(&is_nil/1) |> Enum.sort()
  end

  test "its container is down, and can come up again", ctx do
    app = app!(ctx, "wiki", "public")
    run!(ctx, app)
    save!(app, %{exposure_mode_override: "private"})
    NetnsDaemon.stop_container(ctx.daemon, "c-wiki")

    assert closed_after_pass(ctx) == [host("wiki")]
  end

  describe "another container of the app, which its row does not name," do
    setup ctx do
      app = app!(ctx, "wiki", "public")
      run!(ctx, app, "previous")
      app = save!(app, %{exposure_mode_override: "private"})
      %{app: app}
    end

    test "runs without the check", ctx do
      run!(ctx, ctx.app)
      assert closed_after_pass(ctx) == [host("wiki")]
    end

    test "is stopped, so that only the one with the check has a route", ctx do
      run!(ctx, ctx.app)
      NetnsDaemon.stop_container(ctx.daemon, "previous")
      assert closed_after_pass(ctx) == []
    end

    test "runs while the row names none, as after the operator stopped the app", ctx do
      save!(ctx.app, %{external_id: nil, status: :stopped})
      assert closed_after_pass(ctx) == [host("wiki")]
    end

    test "is of an app that was deleted", ctx do
      Repo.delete!(ctx.app)
      assert closed_after_pass(ctx) == []
    end

    test "is closed before a release starts it again, until it is gone", ctx do
      run!(ctx, ctx.app)
      NetnsDaemon.stop_container(ctx.daemon, "previous")
      assert closed_after_pass(ctx) == []

      assert :ok = Reconciler.close_before_start(["previous"])
      assert closed(ctx) == [host("wiki")]
      # The release has not started it yet.
      assert closed_after_pass(ctx) == [host("wiki")]

      {:ok, _} = Client.post("/containers/previous/start")
      assert closed_after_pass(ctx) == [host("wiki")]

      {:ok, _} = Client.delete("/containers/previous?force=true")
      assert closed_after_pass(ctx) == []
    end

    # It reads a changed file up to two seconds later.
    test "is not started again before Traefik has its route closed", ctx do
      run!(ctx, ctx.app)
      NetnsDaemon.stop_container(ctx.daemon, "previous")
      asked = :counters.new(1, [])

      TraefikAccessStub.stage(%{
        closed_rules: fn ->
          :counters.add(asked, 1, 1)
          {:ok, if(:counters.get(asked, 1) < 3, do: ["Host(`x`)"], else: [host("wiki")])}
        end
      })

      assert :ok = Reconciler.close_before_start(["previous"])
      assert :counters.get(asked, 1) == 3
    end
  end

  describe "a release that gives the app its check" do
    setup ctx do
      app = app!(ctx, "wiki", "public")
      run!(ctx, app)
      app = save!(app, %{exposure_mode_override: "private"})
      assert closed_after_pass(ctx) == [host("wiki")]
      %{app: app}
    end

    test "has the route opened without a pass", ctx do
      assert :ok = Reconciler.open_guarded_routes()
      assert closed(ctx) == [host("wiki")]

      NetnsDaemon.put_labels(ctx.daemon, "c-wiki", DeployedLabels.of(ctx.app))
      assert :ok = Reconciler.open_guarded_routes()
      assert closed(ctx) == []

      # There is nothing to open any more.
      _ = NetnsDaemon.requests(ctx.daemon)
      assert :ok = Reconciler.open_guarded_routes()
      assert NetnsDaemon.requests(ctx.daemon) == []
    end

    test "has it closed again without a pass when it is undone", ctx do
      without = ctx.app |> save!(%{exposure_mode_override: "public"}) |> DeployedLabels.of()
      app = save!(ctx.app, %{exposure_mode_override: "private"})
      NetnsDaemon.put_labels(ctx.daemon, "c-wiki", DeployedLabels.of(app))
      assert closed_after_pass(ctx) == []

      NetnsDaemon.put_labels(ctx.daemon, "c-wiki", without)
      assert :ok = Reconciler.close_unguarded_routes()
      assert closed(ctx) == [host("wiki")]
    end
  end

  test "a release goes on when no reconciler runs, or Docker does not answer", ctx do
    stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, :timeout} end)
    assert :ok = Reconciler.close_before_start(["previous"])

    stop_supervised!(Reconciler)
    NetnsDaemon.stub!(ctx.daemon)
    assert :ok = Reconciler.close_unguarded_routes()
    assert :ok = Reconciler.open_guarded_routes()
  end

  describe "another app on the same host" do
    setup ctx do
      path = &%{"host" => "landing.example.com", "path_prefix" => &1}

      landing =
        app!(ctx, "landing", "public", extra_routes: [%{"path_prefix" => "/a", "port" => 81}])

      matrix =
        app!(ctx, "matrix", "private", additional_domains: [path.("/ab"), path.("/.well-known")])

      for app <- [landing, matrix], do: run!(ctx, app)
      %{landing: landing, matrix: matrix}
    end

    @path "Host(`landing.example.com`) && PathPrefix"

    test "keeps its own paths, those one longer by a router of their own", ctx do
      save!(ctx.landing, %{exposure_mode_override: "sso_protected"})

      assert closed_after_pass(ctx) == [host("landing"), @path <> "(`/a`)"]
      assert rules(ctx, "kept") == [@path <> "(`/ab`)"]

      # With the check they have.
      assert file(ctx) =~ ~s(middlewares: ["matrix-example-com-ipallow@docker"])
    end

    test "has them closed when it is the one without its check, and the other's stay", ctx do
      save!(ctx.matrix, %{exposure_mode_override: "sso_protected"})

      assert closed_after_pass(ctx) ==
               Enum.sort([host("matrix"), @path <> "(`/ab`)", @path <> "(`/.well-known`)"])
    end

    test "has none that is repeated while it is down", ctx do
      save!(ctx.landing, %{exposure_mode_override: "sso_protected"})
      NetnsDaemon.stop_container(ctx.daemon, "c-matrix")
      assert closed_after_pass(ctx) == [host("landing"), @path <> "(`/a`)"]
      assert rules(ctx, "kept") == []
    end
  end

  # The wiki was made internal without a deploy, and another app was given its domain.
  describe "an app without a check whose address another app has now" do
    setup ctx do
      insert(:user, role: :admin)
      old = app!(ctx, "wiki", "public", additional_domains: [%{"host" => "docs.example.com"}])
      run!(ctx, old)
      old = save!(old, %{exposure_mode_override: "service", domain: nil, additional_domains: []})
      new = app!(ctx, "newwiki", "sso_protected", domain: "wiki.example.com")
      run!(ctx, new)
      %{old: old, new: new}
    end

    defp closed_by(app), do: Deployments.get_deployment!(app.id).closed_by_id

    defp told,
      do: for(%{title: "Address closed", body: body} <- Repo.all(Notification), do: body)

    test "has it closed while it runs, and the other app says by which", ctx do
      for _pass <- 1..2, do: assert(closed_after_pass(ctx) == [host("docs"), host("wiki")])

      assert closed_by(ctx.new) == ctx.old.id
      assert closed_by(ctx.old) == nil
      assert [body] = told()
      assert body =~ "wiki.example.com"
      assert body =~ "#{ctx.old.app_template.name} in #{ctx.tenant.name}"

      # Deployed again it has no route.
      NetnsDaemon.put_labels(ctx.daemon, "c-wiki", DeployedLabels.of(ctx.old))
      assert closed_after_pass(ctx) == []
      assert closed_by(ctx.new) == nil
    end

    test "does not have it closed once it is down, and keeps what nobody else has", ctx do
      assert closed_after_pass(ctx) == [host("docs"), host("wiki")]
      NetnsDaemon.stop_container(ctx.daemon, "c-wiki")

      assert closed_after_pass(ctx) == [host("docs")]
      assert closed_by(ctx.new) == nil
    end

    test "has it closed while it is about to come up", ctx do
      both = [host("docs"), host("wiki")]
      NetnsDaemon.put_state(ctx.daemon, "c-wiki", "restarting")
      assert closed_after_pass(ctx) == both

      NetnsDaemon.put_state(ctx.daemon, "c-wiki", "exited")
      hold = Repo.insert!(%Hold{kind: :backup, deployment_ids: [ctx.old.id]})
      assert closed_after_pass(ctx) == both
      Repo.delete!(hold)
      assert closed_after_pass(ctx) == [host("docs")]

      {:ok, release} = Releases.plan_release(ctx.old, [%{type: :app_container}])
      assert closed_after_pass(ctx) == both
      release |> Ecto.Changeset.change(status: :rolled_back) |> Repo.update!()
      assert closed_after_pass(ctx) == [host("docs")]

      assert :ok = Reconciler.close_before_start(["c-wiki"])
      assert closed(ctx) == both
    end

    test "has it closed while the other app is down or lacks its own check", ctx do
      both = [host("docs"), host("wiki")]
      NetnsDaemon.stop_container(ctx.daemon, "c-wiki")
      NetnsDaemon.stop_container(ctx.daemon, "c-newwiki")
      assert closed_after_pass(ctx) == both

      run!(ctx, ctx.new)
      assert closed_after_pass(ctx) == [host("docs")]
      save!(ctx.new, %{exposure_mode_override: "private"})
      assert closed_after_pass(ctx) == both
    end

    test "says nothing while a release is about to take the route away", ctx do
      {:ok, release} = Releases.plan_release(ctx.old, [%{type: :app_container}])
      assert closed_after_pass(ctx) == [host("docs"), host("wiki")]
      assert {closed_by(ctx.new), told()} == {nil, []}

      release |> Ecto.Changeset.change(status: :rolled_back) |> Repo.update!()
      :ok = Reconciler.sync_now()
      assert closed_by(ctx.new) == ctx.old.id
    end
  end

  # A path of the old app outranks the whole host the other one has.
  describe "a path of an app without a check, on a host another app has now" do
    setup ctx do
      insert(:user, role: :admin)
      path = [%{"path_prefix" => "/api", "port" => 81}]
      old = app!(ctx, "wiki", "public", extra_routes: path)
      run!(ctx, old)
      new = app!(ctx, "newwiki", "sso_protected", domain: "wiki.example.com")
      run!(ctx, new)
      NetnsDaemon.stop_container(ctx.daemon, "c-wiki")
      %{old: old, new: new}
    end

    @api "Host(`wiki.example.com`) && PathPrefix(`/api`)"

    test "stays closed while that app is down, and the other one says by which", ctx do
      save!(ctx.old, %{exposure_mode_override: "service", domain: nil})
      for _pass <- 1..2, do: assert(closed_after_pass(ctx) == [@api])

      assert closed_by(ctx.new) == ctx.old.id
      assert [body] = told()
      assert body =~ "#{ctx.old.app_template.name} in #{ctx.tenant.name}"
      assert body =~ "a path"

      # It is down, so there is nothing to stop.
      refute body =~ "stop"
    end

    test "is told of too when both apps have the address in their settings", ctx do
      save!(ctx.old, %{exposure_mode_override: "private"})
      assert closed_after_pass(ctx) == [@api]
      assert closed_by(ctx.new) == ctx.old.id
    end

    # It is not the other app's: its settings give the first one that path and no more.
    test "is not told of when it is the app's own path on the other's host", ctx do
      save!(ctx.old, %{
        exposure_mode_override: "private",
        domain: "old.example.com",
        extra_routes: [],
        additional_domains: [
          %{"host" => "wiki.example.com", "path_prefix" => "/api", "port" => 81}
        ]
      })

      assert closed_after_pass(ctx) == [@api]
      assert {closed_by(ctx.new), told()} == {nil, []}
    end
  end

  # Deleted by an operator while the pass goes on.
  test "an app that is deleted while its routes are closed does not stop the pass", ctx do
    # The pass the reconciler starts with reads the file too.
    assert closed_after_pass(ctx) == []
    insert(:user, role: :admin)
    old = app!(ctx, "wiki", "public")
    run!(ctx, old)
    save!(old, %{exposure_mode_override: "service", domain: nil})
    new = app!(ctx, "newwiki", "sso_protected", domain: "wiki.example.com")
    run!(ctx, new)
    reconciler = Process.whereis(Reconciler)

    stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
      if path =~ "closed.yml",
        do: Repo.delete_all(from(d in Deployments.Deployment, where: d.id == ^old.id))

      NetnsDaemon.get(ctx.daemon, path)
    end)

    assert closed_after_pass(ctx) == [host("wiki")]
    assert Process.whereis(Reconciler) == reconciler
    assert {closed_by(new), told()} == {nil, []}
  end

  # The wiki's container lacks its check, and another app has its address.
  describe "once a failed release has given a stack back" do
    setup ctx do
      old = app!(ctx, "wiki", "public")
      run!(ctx, old)
      old = save!(old, %{exposure_mode_override: "service", domain: nil})
      new = app!(ctx, "newwiki", "sso_protected", domain: "wiki.example.com")
      run!(ctx, new)
      %{old: old}
    end

    defp give_back!(ctx, running?) do
      {:ok, record} = DockerEngine.set_aside_record("c-wiki")
      NetnsDaemon.stop_container(ctx.daemon, "c-wiki")
      {:ok, release} = Releases.plan_release(ctx.old, [%{type: :set_aside_stack}])
      record = Map.merge(record, %{"deployment_id" => ctx.old.id, "running" => running?})

      row = %{
        "deployment_id" => ctx.old.id,
        "external_id" => "c-wiki",
        "status" => "stopped",
        "error_message" => nil,
        "netns_parent_external_id" => nil
      }

      handle = %{"deployment_ids" => [ctx.old.id], "rows" => [row], "set_aside" => [record]}

      assert :ok = SetAsideStack.compensate(%{resource_handle: handle}, %{release: release})
      release |> Ecto.Changeset.change(status: :rolled_back) |> Repo.update!()
    end

    test "a container that was stopped before is not about to start", ctx do
      give_back!(ctx, false)
      assert closed_after_pass(ctx) == []
    end

    test "one that runs is closed, and is not about to start after it went down", ctx do
      give_back!(ctx, true)
      assert closed(ctx) == [host("wiki")]
      NetnsDaemon.stop_container(ctx.daemon, "c-wiki")
      assert closed_after_pass(ctx) == []
    end
  end

  describe "when Docker does not list what is there" do
    setup ctx do
      wiki = app!(ctx, "wiki", "public")
      run!(ctx, wiki, "previous")
      wiki = save!(wiki, %{exposure_mode_override: "private"})
      run!(ctx, wiki)
      other = app!(ctx, "other", "public")
      run!(ctx, other)
      save!(other, %{exposure_mode_override: "private"})
      :ok
    end

    defp list_fails(ctx) do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/json?all=true", _opts -> {:error, :timeout}
        path, _opts -> NetnsDaemon.get(ctx.daemon, path)
      end)
    end

    test "what was closed stays, also that of a container no row names", ctx do
      both = [host("other"), host("wiki")]
      assert closed_after_pass(ctx) == both
      list_fails(ctx)
      assert closed_after_pass(ctx) == both
    end

    test "a release that is about to start one logs that its routes are not closed", ctx do
      NetnsDaemon.stop_container(ctx.daemon, "previous")
      assert closed_after_pass(ctx) == [host("other")]
      list_fails(ctx)

      log = capture_log(fn -> assert :ok = Reconciler.close_before_start(["previous"]) end)
      assert log =~ "a release goes on with routes as they are"
      assert log =~ "timeout"

      # And it is closed as soon as Docker lists it again.
      NetnsDaemon.stub!(ctx.daemon)
      assert closed_after_pass(ctx) == [host("other"), host("wiki")]
    end
  end

  describe "behind a VPN container" do
    setup ctx do
      vpn = app!(ctx, "vpn", "service", domain: nil)

      [films, series] =
        for {slug, port} <- [{"films", 7878}, {"series", 8989}],
            do: app!(ctx, slug, "public", port: port, network_parent_id: vpn.id)

      run!(ctx, vpn)
      %{vpn: vpn, films: films, series: series}
    end

    test "only the routes of the app that lacks its check", ctx do
      save!(ctx.films, %{exposure_mode_override: "sso_protected"})
      assert closed_after_pass(ctx) == [host("films")]
    end

    # No app on it can be reached then, and a route of the app may be one HIAB cannot tell.
    test "every route on a container that does not say whose they are", ctx do
      before_owners!(ctx, ctx.vpn)
      assert closed_after_pass(ctx) == []

      save!(ctx.films, %{exposure_mode_override: "sso_protected"})
      assert closed_after_pass(ctx) == [host("films"), host("series")]
      assert Deployments.get_deployment!(ctx.series.id).closed_by_id == nil
    end

    test "every route on such a container when an app on it was made internal", ctx do
      before_owners!(ctx, ctx.vpn)
      save!(ctx.films, %{exposure_mode_override: "service"})
      assert closed_after_pass(ctx) == [host("films"), host("series")]
    end

    test "those of an app that left and is still in it", ctx do
      NetnsDaemon.put_container(ctx.daemon, "c-films", "films", ["container:c-vpn"])
      save!(ctx.films, %{netns_parent_external_id: "c-vpn", network_parent_id: nil})
      save!(ctx.films, %{exposure_mode_override: "private"})
      assert closed_after_pass(ctx) == [host("films")]
    end

    test "those of one that runs beside the one its row names", ctx do
      run!(ctx, ctx.vpn, "previous")
      save!(ctx.films, %{exposure_mode_override: "private"})
      NetnsDaemon.put_labels(ctx.daemon, "c-vpn", DeployedLabels.of(ctx.vpn))
      assert closed_after_pass(ctx) == [host("films")]
    end
  end

  # A service whose update adds the check goes back to the spec before it when a new task
  # fails, by itself while it is updating and because a release says so afterwards.
  describe "a Swarm service" do
    setup ctx do
      StackDaemon.put_env(:orchestrator, DockerSwarm)
      app = app!(ctx, "wiki", "public")
      {:ok, services} = Agent.start_link(fn -> [] end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services/c-wiki", _opts ->
          {:ok, Agent.get(services, &hd/1)}

        "/services" <> _, _opts ->
          {:ok, Agent.get(services, & &1)}

        "/tasks" <> _, _opts ->
          {:ok, []}

        "/networks/" <> name = path, _opts ->
          with {:ok, network} <- NetnsDaemon.get(ctx.daemon, path),
               do: {:ok, Map.put(network, "Id", name)}

        path, _opts ->
          NetnsDaemon.get(ctx.daemon, path)
      end)

      without = DeployedLabels.of(app)
      app = save!(app, %{exposure_mode_override: "private"})
      %{app: app, services: services, without: without, with: DeployedLabels.of(app)}
    end

    defp service!(ctx, state, labels, previous) do
      spec = &%{"Name" => "wiki", "Labels" => &1, "TaskTemplate" => %{"ContainerSpec" => %{}}}

      service = %{
        "ID" => "c-wiki",
        "Spec" => spec.(labels),
        "PreviousSpec" => previous && spec.(previous),
        "UpdateStatus" => %{"State" => state}
      }

      Agent.update(ctx.services, fn _ -> [service] end)
    end

    test "is closed until its update has completed", ctx do
      service!(ctx, "completed", ctx.without, nil)
      assert closed_after_pass(ctx) == [host("wiki")]

      service!(ctx, "updating", ctx.with, ctx.without)
      assert closed_after_pass(ctx) == [host("wiki")]

      service!(ctx, "completed", ctx.with, ctx.without)
      assert closed_after_pass(ctx) == []
    end

    test "is closed from before a release puts it back until that release has ended", ctx do
      {:ok, release} = Releases.plan_release(ctx.app, [%{type: :app_container}])
      service!(ctx, "completed", ctx.with, ctx.without)
      assert closed_after_pass(ctx) == []

      assert :ok = Reconciler.close_before_start(["c-wiki"])
      assert closed(ctx) == [host("wiki")]
      assert closed_after_pass(ctx) == [host("wiki")]

      release |> Ecto.Changeset.change(status: :rolled_back) |> Repo.update!()
      assert closed_after_pass(ctx) == []
    end
  end

  # Releases v0.0.24 to v0.0.34 wrote no check on the route of a path.
  test "a path that an older container has without its check, and the settings no longer", ctx do
    app =
      app!(ctx, "wiki", "sso_protected", extra_routes: [%{"path_prefix" => "/ws", "port" => 81}])

    run!(ctx, app)
    before_owners!(ctx, app, ["traefik.http.routers.wiki-example-com-ws.middlewares"])
    save!(app, %{extra_routes: []})

    assert closed_after_pass(ctx) == [host("wiki"), host("wiki") <> " && PathPrefix(`/ws`)"]
  end
end
