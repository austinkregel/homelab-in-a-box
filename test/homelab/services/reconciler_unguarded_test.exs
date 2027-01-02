defmodule Homelab.Services.ReconcilerUnguardedTest do
  @moduledoc """
  A container keeps the labels it was created with. After a change of access mode that no
  deploy has applied, it runs on with the previous mode's guard, or none. Traefik must not
  serve it, whatever puts apps on Traefik's network, and the operator is told once.
  """
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.Releases
  alias Homelab.Infrastructure
  alias Homelab.Notifications.Notification
  alias Homelab.Repo
  alias Homelab.Services.Reconciler
  alias Homelab.Test.DeployedLabels

  @moduletag :capture_log

  setup :set_mox_global

  setup do
    insert(:user, role: :admin)
    Homelab.Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
    test = self()
    {:ok, containers} = Agent.start_link(fn -> %{} end)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, Agent.get(containers, &Map.values/1)} end)
    |> stub(:get_service, fn id ->
      case Agent.get(containers, & &1[id]) do
        nil -> {:error, :not_found}
        container -> {:ok, container}
      end
    end)
    |> stub(:publish, fn id, _network ->
      send(test, {:published, id})
      :ok
    end)
    |> stub(:unpublish, fn id, _network ->
      send(test, {:unpublished, id})
      :ok
    end)

    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    # Every route network exists, none is left over, and Traefik joins the ones it is
    # asked to.
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{
           "Id" => "traefik-id",
           "NetworkSettings" => %{"Networks" => %{Infrastructure.internal_network() => %{}}}
         }}

      "/networks/homelab_route_" <> _id, _opts ->
        {:ok, %{"Name" => "a route network"}}

      "/networks?filters=" <> _route_networks, _opts ->
        {:ok, []}
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn "/networks/homelab_route_" <> _connect,
                                               %{"Container" => "traefik-id"},
                                               _opts ->
      {:ok, %{}}
    end)

    start_supervised!({Reconciler, interval: :manual})
    # Past the pass it makes on its own when it starts.
    :ok = Reconciler.sync_now()
    %{containers: containers}
  end

  defp app!(id, mode, attrs \\ []) do
    insert(
      :deployment,
      Keyword.merge(
        [
          tenant: insert(:tenant),
          app_template: insert(:app_template, name: id, health_check: %{}),
          exposure_mode_override: to_string(mode),
          status: :running,
          domain: "#{id}.example.test",
          external_id: id
        ],
        attrs
      )
    )
  end

  # Runs the container the app gets when it is deployed as its row is now.
  defp deploy!(containers, app) do
    container = %{
      id: app.external_id,
      name: app.external_id,
      state: :running,
      health: :none,
      replicas: 1,
      image: "testapp:latest",
      labels: DeployedLabels.of(app),
      exit_code: nil,
      restarts: 0,
      started_at: DateTime.add(DateTime.utc_now(), -60, :second)
    }

    Agent.update(containers, &Map.put(&1, app.external_id, container))
  end

  defp set_access!(app, mode) do
    {:ok, app} =
      app.id
      |> Deployments.get_deployment!()
      |> Deployments.update_deployment(%{exposure_mode_override: to_string(mode)})

    app
  end

  defp sync!, do: :ok = Reconciler.sync_now()
  defp row(app), do: Deployments.get_deployment!(app.id)
  defp alerts, do: Notification |> Repo.all() |> Enum.map(&{&1.title, &1.body})

  test "a container has to have the guard its access mode asks for", %{containers: containers} do
    modes = [:public, :sso_protected, :private]

    apps =
      for was <- modes, now <- modes do
        app = app!("#{was}-#{now}" |> String.replace("_", ""), was)
        deploy!(containers, app)
        {app.external_id, now == :public or now == was, set_access!(app, now)}
      end

    sync!()

    for {id, guarded?, app} <- apps do
      if guarded? do
        assert_received {:published, ^id}
        refute_received {:unpublished, ^id}
        assert row(app).unguarded_at == nil
      else
        assert_received {:unpublished, ^id}
        refute_received {:published, ^id}
        assert %DateTime{} = row(app).unguarded_at
      end
    end
  end

  test "one without it is not put back when another app's deploy checks Traefik", %{
    containers: containers
  } do
    app = app!("wiki", :public)
    deploy!(containers, app)
    set_access!(app, :private)
    other = app!("blog", :sso_protected)
    deploy!(containers, other)

    assert :ok = Infrastructure.sync_traefik_networks()

    assert_received {:published, "blog"}
    refute_received {:published, "wiki"}
  end

  test "the operator is told once, however often HIAB looks and restarts", %{
    containers: containers
  } do
    app = app!("wiki", :public)
    deploy!(containers, app)
    set_access!(app, :sso_protected)
    Phoenix.PubSub.subscribe(Homelab.PubSub, "deployments:status")

    sync!()
    sync!()
    stop_supervised!(Reconciler)
    start_supervised!({Reconciler, interval: :manual})
    sync!()

    assert [{"Taken off Traefik", body}] = alerts()
    assert body =~ "wiki.example.test: The running version has no SSO check"
    assert body =~ "Deploy the app again"

    id = app.id
    assert_received {:deployment_status, ^id, :running}
    refute_received {:deployment_status, ^id, _}
  end

  test "a deploy that adds the guard brings the app back", %{containers: containers} do
    app = app!("wiki", :public)
    deploy!(containers, app)
    app = set_access!(app, :private)
    sync!()
    assert %DateTime{} = row(app).unguarded_at

    deploy!(containers, app)
    sync!()

    assert_received {:published, "wiki"}
    assert row(app).unguarded_at == nil

    # A later change is a new reason to tell.
    set_access!(app, :sso_protected)
    sync!()
    assert length(alerts()) == 2
  end

  test "choosing the access the container has brings it back too", %{containers: containers} do
    app = app!("wiki", :public)
    deploy!(containers, app)
    set_access!(app, :private)
    sync!()
    refute_received {:published, "wiki"}

    set_access!(app, :public)
    sync!()

    assert_received {:published, "wiki"}
    assert row(app).unguarded_at == nil
  end

  # A save changes the access mode first, and plans its deploy after.
  test "nobody is told while a deploy is about to add the guard, but it is off Traefik", %{
    containers: containers
  } do
    app = app!("wiki", :public)
    deploy!(containers, app)
    app = set_access!(app, :private)
    {:ok, release} = Releases.plan_release(app, [%{type: :app_container}])

    sync!()

    assert_received {:unpublished, "wiki"}
    refute_received {:published, _}
    assert alerts() == []

    {:ok, _} = Releases.transition_release(release, :failed, [:planning])
    sync!()

    assert [{"Taken off Traefik", _}] = alerts()
  end

  # A save while another app's deploy covers this one is kept, and not applied.
  test "the operator is told once another app's deploy that covers it has ended", %{
    containers: containers
  } do
    app = app!("db-ui", :public)
    deploy!(containers, app)
    set_access!(app, :sso_protected)
    other = app!("blog", :sso_protected)
    deploy!(containers, other)

    {:ok, release} =
      Releases.plan_release(other, [
        %{type: :dependency_container, resource_handle: %{"deployment_id" => app.id}},
        %{type: :app_container}
      ])

    sync!()
    assert alerts() == []

    {:ok, _} = Releases.transition_release(release, :running, [:planning])
    sync!()

    assert [{"Taken off Traefik", "db-ui.example.test: " <> _}] = alerts()
  end

  test "nobody is told it was taken off when Docker refused", %{containers: containers} do
    app = app!("wiki", :public)
    deploy!(containers, app)
    set_access!(app, :private)
    stub(Homelab.Mocks.Orchestrator, :unpublish, fn _id, _network -> {:error, :refused} end)

    sync!()

    assert alerts() == []
    refute_received {:published, _}
  end

  # How the settings page saves an app whose only route was removed.
  test "an app made internal, its domain removed, is off Traefik though no deploy applied it", %{
    containers: containers
  } do
    app = app!("wiki", :public)
    deploy!(containers, app)

    {:ok, _} =
      app.id
      |> Deployments.get_deployment!()
      |> Deployments.update_deployment(%{exposure_mode_override: "service", domain: nil})

    sync!()

    assert_received {:unpublished, "wiki"}
    refute_received {:published, _}
    assert %DateTime{} = row(app).unguarded_at
    assert [{"Taken off Traefik", body}] = alerts()
    assert body =~ "still has the route of its previous access mode"
  end

  test "a public app whose domain was removed is off Traefik, and that is no alert", %{
    containers: containers
  } do
    app = app!("wiki", :public)
    deploy!(containers, app)
    {:ok, _} = Deployments.update_deployment(row(app), %{domain: nil})

    sync!()

    assert_received {:unpublished, "wiki"}
    assert row(app).unguarded_at == nil
    assert alerts() == []
  end

  test "an app that never had a route is not asked for", %{containers: containers} do
    deploy!(containers, app!("queue", :service, domain: nil))

    sync!()

    refute_received {:unpublished, _}
    refute_received {:published, _}
  end

  test "an app whose container is gone keeps what was found of it", %{containers: containers} do
    app = app!("wiki", :public)
    deploy!(containers, app)
    set_access!(app, :private)
    sync!()

    Agent.update(containers, &Map.delete(&1, "wiki"))
    sync!()

    assert %DateTime{} = row(app).unguarded_at
  end

  describe "behind a VPN container, which carries the routes of the apps in its network" do
    setup %{containers: containers} do
      donor = app!("vpn", :service, domain: nil)

      [changed, other] =
        for {id, port} <- [{"films", 7878}, {"series", 8989}] do
          template =
            insert(:app_template, name: id, health_check: %{}, ports: [%{"internal" => port}])

          app!(id, :public,
            app_template: template,
            network_parent_id: donor.id,
            tenant: donor.tenant
          )
        end

      for app <- [donor, changed, other], do: deploy!(containers, app)
      %{donor: donor, changed: changed, other: other}
    end

    test "the VPN container is on Traefik's network for them", _ctx do
      sync!()

      assert_received {:published, "vpn"}
      refute_received {:unpublished, _}
      assert alerts() == []
    end

    test "it is taken off when one of them lacks its guard", ctx do
      set_access!(ctx.changed, :sso_protected)

      sync!()
      assert :ok = Infrastructure.sync_traefik_networks()
      assert Deployments.ensure_ingress_membership(ctx.donor) == :unguarded

      assert_received {:unpublished, "vpn"}
      refute_received {:published, _}
      assert %DateTime{} = row(ctx.changed).unguarded_at
      for app <- [ctx.donor, ctx.other], do: assert(row(app).unguarded_at == nil)

      assert [{"Taken off Traefik", body}] = alerts()
      assert body =~ "films.example.test: The running version has no SSO check"
      assert body =~ "no app that uses the network of vpn can be reached"
    end

    test "it stays for the guarded ones when a public one leaves without a deploy", ctx do
      set_access!(ctx.other, :sso_protected)
      deploy!(ctx.containers, ctx.donor)
      rename = &(&1 |> Deployments.update_deployment(%{domain: "movies.example.test"}) |> elem(1))

      for leave <- [rename, &Repo.delete!/1] do
        ctx.changed.id |> Deployments.get_deployment!() |> leave.()
        sync!()
        assert_received {:published, "vpn"}
        refute_received {:unpublished, "vpn"}
      end

      assert row(ctx.other).unguarded_at == nil
      refute "Taken off Traefik" in Enum.map(alerts(), &elem(&1, 0))
    end

    test "it is taken off for a route one of them is not to have any more", ctx do
      set_access!(ctx.changed, :service)

      sync!()

      assert_received {:unpublished, "vpn"}
      assert [{"Taken off Traefik", body}] = alerts()
      assert body =~ "still has the route of its previous access mode"
    end

    # Its container is replaced by the deploy, which failed.
    test "it is taken off for one that left and whose container is still in there", ctx do
      runs_in(ctx, ctx.changed, "vpn", "vpn")
      leave!(ctx.changed, :sso_protected)

      sync!()
      assert Deployments.ensure_ingress_membership(row(ctx.donor)) == :unguarded

      assert_received {:unpublished, "vpn"}
      refute_received {:published, _}
      assert %DateTime{} = row(ctx.changed).unguarded_at
      assert [{"Taken off Traefik", body}] = alerts()
      assert body =~ "films.example.test: The running version has no SSO check"

      # A release that holds the VPN container keeps what was found.
      {:ok, _} = Releases.plan_release(ctx.donor, [%{type: :app_container}])
      sync!()
      assert %DateTime{} = row(ctx.changed).unguarded_at
    end

    test "it stays once the container of one that left is out of there", ctx do
      runs_in(ctx, ctx.changed, nil, "vpn")
      leave!(ctx.changed, :sso_protected)

      sync!()

      assert_received {:published, "vpn"}
      refute_received {:unpublished, "vpn"}
      assert row(ctx.changed).unguarded_at == nil
    end

    test "it is taken off when Docker does not say where that container is", ctx do
      runs_in(ctx, ctx.changed, "vpn", "vpn")
      leave!(ctx.changed, :sso_protected)
      get_service = fn _id -> {:error, {:connection_error, :down}} end
      stub(Homelab.Mocks.Orchestrator, :get_service, get_service)

      sync!()

      assert_received {:unpublished, "vpn"}
    end

    # It is reached through its own container until it is deployed into the network.
    test "one that joined and was not deployed since is taken off on its own", ctx do
      template = insert(:app_template, name: "books", ports: [%{"internal" => 8787}])
      app = app!("books", :public, tenant: ctx.donor.tenant, app_template: template)
      deploy!(ctx.containers, app)
      runs_in(ctx, app, nil, nil)

      {:ok, _} =
        Deployments.update_deployment(app, %{
          network_parent_id: ctx.donor.id,
          exposure_mode_override: "private"
        })

      sync!()

      assert_received {:unpublished, "books"}
      assert_received {:published, "vpn"}
      assert %DateTime{} = row(app).unguarded_at
    end

    # Has the container of `app` use the network of the container `id`, or one of its own,
    # while its row says it was created in that of `recorded`.
    defp runs_in(ctx, app, id, recorded) do
      Agent.update(ctx.containers, &put_in(&1[app.external_id][:network_of], id))

      {:ok, _} =
        app.id
        |> Deployments.get_deployment!()
        |> Deployments.update_deployment(%{netns_parent_external_id: recorded})
    end

    defp leave!(app, mode) do
      {:ok, _} =
        app.id
        |> Deployments.get_deployment!()
        |> Deployments.update_deployment(%{
          network_parent_id: nil,
          exposure_mode_override: to_string(mode)
        })
    end

    test "it is put back once it is deployed with the guard", ctx do
      set_access!(ctx.changed, :sso_protected)
      sync!()

      deploy!(ctx.containers, ctx.donor)
      sync!()

      assert_received {:published, "vpn"}
      assert row(ctx.changed).unguarded_at == nil
    end
  end
end
