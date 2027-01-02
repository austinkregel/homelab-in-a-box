defmodule Homelab.Services.AppComesBackDaemonTest do
  @moduledoc """
  An app that goes down and comes up again on a real daemon, behind a Traefik with HIAB's
  provider settings (`:integration`; see `Homelab.LiveStack`): what its row says and what a
  visitor gets. The event listener and the reconciler run as they do in HIAB, except that
  the test asks for the reconciler's passes.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 300_000

  import Homelab.Factory
  import Homelab.LiveApp
  import Homelab.LiveStack
  import Mox, only: [set_mox_global: 1]

  alias Homelab.{Deployments, Infrastructure, Settings, StackDaemon, SwarmTestDaemon}
  alias Homelab.Deployments.{ReleaseRunner, Releases, RouteNetwork, SpecBuilder}
  alias Homelab.Docker.{Client, Network}
  alias Homelab.Notifications.Notification
  alias Homelab.Services.{DockerEventListener, Reconciler}

  @image "nginx:1.27-alpine"

  # Serves until the file /tmp/bad is there, and then exits with code 3 at every start.
  @breakable [
    "sh",
    "-c",
    "if [ -f /tmp/bad ]; then exit 3; fi; exec nginx -g 'daemon off;'"
  ]

  setup :set_mox_global

  setup do
    slug = "comesback#{System.unique_integer([:positive])}"
    start!(slug)
    without_ingress_or_dns!()
    SwarmTestDaemon.pull!(@image)
    StackDaemon.put_env(:await_health_interval_ms, 200)
    StackDaemon.put_env(:await_health_stable_ms, 2_000)
    StackDaemon.put_env(:reconciler, stable_ms: 2_000)
    insert(:user, role: :admin)

    start_traefik!()

    visitor =
      start_container!("hiabtest-visitor", %{
        "Image" => @image,
        "HostConfig" => %{"NetworkMode" => ingress()}
      })

    # On the space's network too: the overlay network of a Swarm manager leaves the node
    # with the last container that runs on it, and a stopped app could not start again.
    network = "homelab_tenant_#{slug}"
    assert :ok = Network.ensure(network)
    assert {:ok, _} = Client.post("/networks/#{network}/connect", %{"Container" => visitor})

    start_supervised!(DockerEventListener)
    start_supervised!({Reconciler, interval: :manual})
    %{visitor: visitor, space: insert(:tenant, slug: slug)}
  end

  defp app!(space, slug, template \\ [], attrs \\ []) do
    template =
      insert(
        :app_template,
        Keyword.merge(
          [
            slug: slug,
            image: @image,
            exposure_mode: :public,
            health_check: %{},
            ports: [%{"container" => 80, "protocol" => "tcp"}],
            volumes: [],
            default_env: %{},
            resource_limits: %{}
          ],
          template
        )
      )

    app =
      insert(
        :deployment,
        Keyword.merge(
          [tenant: space, app_template: template, domain: "#{slug}.example.test"],
          attrs
        )
      )

    deploy!(app)
    row(app)
  end

  defp row(app), do: Deployments.get_deployment!(app.id)

  # What was told about `app`. The reconciler also tells of a container that another test
  # file left on the daemon.
  defp alerts(app) do
    link = "/deployments/#{app.id}"
    for(%{link: ^link, title: title} <- Repo.all(Notification), do: title) |> Enum.sort()
  end

  # The row after a pass of the reconciler, and the status a visitor gets from Traefik,
  # which is 404 for a name it has no route for. "000" is no answer within 3 s: for a moment
  # after a container has gone, Traefik still asks at its address.
  defp seen(app, visitor) do
    :ok = Reconciler.sync_now(30_000)
    {row(app).status, visit(app, visitor)}
  end

  defp visit(app, visitor) do
    {_, status} =
      exec!(visitor, [
        "curl",
        "-sk",
        # A TCP route takes no client that asks for HTTP in the handshake.
        "--no-alpn",
        "--max-time",
        "3",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code}",
        "--connect-to",
        "#{app.domain}:443:homelab-traefik:443",
        "https://#{app.domain}/"
      ])

    status
  end

  # What the deploy of another app does on the way: every routed app is put on Traefik's
  # network again, and a container event makes Traefik look at all of them.
  defp deploy_of_another_app!(another) do
    assert :ok = Infrastructure.sync_traefik_networks()
    assert {:ok, _} = Client.post("/containers/#{another}/restart?t=0")
  end

  # Traefik keeps a route until the next event, and nothing answers behind it.
  defp not_reached!(app, visitor) do
    for _ <- 1..5 do
      assert visit(app, visitor) in ["000", "404", "502", "503", "504"]
      Process.sleep(500)
    end
  end

  defp becomes!(app, visitor, expected),
    do: assert(eventually(fn -> seen(app, visitor) end, &(&1 == expected), 40))

  defp stays!(app, visitor, expected) do
    for _ <- 1..5 do
      assert seen(app, visitor) == expected
      Process.sleep(1_000)
    end
  end

  test "an app restarted from HIAB is running and reached again", ctx do
    app = app!(ctx.space, "restarted")
    becomes!(app, ctx.visitor, {:running, "200"})

    assert {:ok, _} = Deployments.restart_deployment(app)

    becomes!(app, ctx.visitor, {:running, "200"})
    stays!(app, ctx.visitor, {:running, "200"})
    assert row(app).external_id == app.external_id
  end

  test "an app that recovers from a failing healthcheck is running and reached again", ctx do
    check = %{"test" => ["CMD-SHELL", "[ ! -f /tmp/bad ]"], "interval" => 1, "retries" => 2}
    app = app!(ctx.space, "unhealthy", health_check: check)
    becomes!(app, ctx.visitor, {:running, "200"})

    exec!(app, ["touch", "/tmp/bad"])
    becomes!(app, ctx.visitor, {:deploying, "404"})

    exec!(app, ["rm", "/tmp/bad"])
    becomes!(app, ctx.visitor, {:running, "200"})
  end

  # nginx exits 0 on SIGTERM, which is what the daemon sends it when it stops itself.
  test "an app that exits without an error is started again, running and reached", ctx do
    app = app!(ctx.space, "exits")
    becomes!(app, ctx.visitor, {:running, "200"})
    before = started_at(app)

    exec!(app, ["sh", "-c", "kill -TERM 1"])

    assert eventually(fn -> inspect!(app)["State"] end, &(&1["StartedAt"] > before), 20)
    becomes!(app, ctx.visitor, {:running, "200"})
  end

  test "an app that starts to crash at every start is failed with the reason, once", ctx do
    # The first exit is one with an error too, which the event listener writes on the row.
    crashes = "[ -f /tmp/bad ] || nginx -g 'daemon off;'; touch /tmp/bad; exit 3"
    app = app!(ctx.space, "crashing", command: ["sh", "-c", crashes])
    becomes!(app, ctx.visitor, {:running, "200"})

    exec!(app, ["nginx", "-s", "stop"])

    assert eventually(
             fn ->
               seen(app, ctx.visitor)
               row(app)
             end,
             &(&1.status == :failed and &1.error_message =~ "keeps exiting with code 3"),
             40
           )

    stays!(app, ctx.visitor, {:failed, "404"})

    assert alerts(app) == ["Container keeps exiting"]

    # No endpoint is left behind by the passes made while it was waiting to be started.
    assert {:ok, _} = Client.delete("/containers/#{app.external_id}?force=true")
    assert {:ok, %{"Containers" => attached}} = Client.get("/networks/#{RouteNetwork.name(app)}")
    refute Enum.any?(attached, fn {_id, %{"Name" => name}} -> name =~ "crashing" end)
  end

  test "an app stopped with docker stop stays stopped, and is reached once it is started",
       ctx do
    app = app!(ctx.space, "stopped")
    becomes!(app, ctx.visitor, {:running, "200"})

    assert {:ok, _} = Client.post("/containers/#{app.external_id}/stop")
    becomes!(app, ctx.visitor, {:stopped, "404"})
    stays!(app, ctx.visitor, {:stopped, "404"})

    assert {:ok, _} = Client.post("/containers/#{app.external_id}/start")
    becomes!(app, ctx.visitor, {:running, "200"})
  end

  test "an app the operator stopped is not brought back", ctx do
    app = app!(ctx.space, "off")
    becomes!(app, ctx.visitor, {:running, "200"})

    assert {:ok, _} = Deployments.stop_deployment(app)

    becomes!(app, ctx.visitor, {:stopped, "404"})
    stays!(app, ctx.visitor, {:stopped, "404"})
    assert %{external_id: nil} = row(app)
  end

  # The deploy that failed gives the previous container back, which has the labels it was
  # created with: no allowlist.
  test "an app whose change to LAN only failed to deploy is not reached without it", ctx do
    app = app!(ctx.space, "narrowed", command: @breakable)
    becomes!(app, ctx.visitor, {:running, "200"})

    {:ok, app} =
      Deployments.update_deployment(app, %{
        exposure_mode_override: "private",
        command_override: ["sh", "-c", "sleep 1; exit 3"]
      })

    assert {:ok, release} = Deployments.reconverge_release(app)
    started = System.monotonic_time(:millisecond)
    assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")
    assert System.monotonic_time(:millisecond) - started < 30_000

    assert %{"State" => %{"Running" => true}} = inspect!(app)

    another = another_container!()
    :ok = Reconciler.sync_now(30_000)
    not_reached!(app, ctx.visitor)
    deploy_of_another_app!(another)
    not_reached!(app, ctx.visitor)
    refute RouteNetwork.name(app) in networks(app)

    :ok = Reconciler.sync_now(30_000)
    assert alerts(app) == ["Release rolled back", "Taken off Traefik"]

    # The visitor is on the host's own networks, which the allowlist lets in.
    {:ok, app} = Deployments.update_deployment(row(app), %{command_override: @breakable})
    assert {:ok, release} = Deployments.reconverge_release(app)
    run!(release)
    becomes!(app, ctx.visitor, {:running, "200"})
    assert row(app).unguarded_at == nil
  end

  # Traefik is on no network the two apps share, so nothing but their own networks leads it
  # to either of them.
  test "an app whose change of access failed is not reached beside one with a TCP route",
       ctx do
    assert :ok = Infrastructure.ensure_postgres_tls_options()
    route = %{"host" => "database.example.test", "port" => 80}
    app!(ctx.space, "database", [exposure_mode: :service], domain: nil, tcp_routes: [route])
    over_tcp = %{domain: route["host"]}
    assert eventually(fn -> visit(over_tcp, ctx.visitor) end, &(&1 == "200"), 40)
    {:ok, _} = Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
    on_exit(fn -> Settings.evict("forward_auth_address") end)

    for mode <- ["sso_protected", "private"] do
      app = app!(ctx.space, String.replace(mode, "_", "-"), command: @breakable)
      becomes!(app, ctx.visitor, {:running, "200"})
      assert from_traefik(app) == [:reached, :not_reached]

      change_fails!(app, %{exposure_mode_override: mode})
      :ok = Reconciler.sync_now(30_000)
      not_reached!(app, ctx.visitor)
      assert from_traefik(app) == [:not_reached]

      deploy_of_another_app!(another_container!("hiabtest-#{app.id}"))
      not_reached!(app, ctx.visitor)
      assert from_traefik(app) == [:not_reached]
      assert visit(over_tcp, ctx.visitor) == "200"
    end
  end

  # Traefik asks the app at the forward auth address by its name, on the space's network.
  # That network leads it to every other app of the space too.
  test "an app whose change of access failed is not reached where Traefik still can", ctx do
    app!(ctx.space, "outpost", [exposure_mode: :service], domain: nil)
    address = "http://#{SpecBuilder.service_name(ctx.space, %{slug: "outpost"})}/"
    {:ok, _} = Settings.set("forward_auth_address", address)
    on_exit(fn -> Settings.evict("forward_auth_address") end)
    assert :ok = Infrastructure.sync_traefik_networks()

    app = app!(ctx.space, "signin", command: @breakable)
    becomes!(app, ctx.visitor, {:running, "200"})

    change_fails!(app, %{exposure_mode_override: "sso_protected"})
    :ok = Reconciler.sync_now(30_000)
    assert from_traefik(app) == [:reached]
    not_reached!(app, ctx.visitor)
    deploy_of_another_app!(another_container!())
    not_reached!(app, ctx.visitor)
    assert from_traefik(app) == [:reached]
    assert visit(app, ctx.visitor) == "503"

    {:ok, app} = Deployments.update_deployment(row(app), %{command_override: @breakable})
    assert {:ok, release} = Deployments.reconverge_release(app)
    run!(release)
    becomes!(app, ctx.visitor, {:running, "200"})
  end

  # It runs in the network of the VPN container until a deploy succeeds, and that container
  # has the routes it had there.
  test "an app that left another's network, and failed to deploy, is not reached without \
its check",
       ctx do
    vpn = vpn!(ctx.space)
    films = behind!(vpn, "films", 80, exposure_mode_override: "public")
    deploy_stack!(vpn)
    becomes!(films, ctx.visitor, {:running, "200"})

    change_fails!(films, %{network_parent_id: nil, exposure_mode_override: "private"})
    :ok = Reconciler.sync_now(30_000)
    not_reached!(films, ctx.visitor)
    deploy_of_another_app!(another_container!())
    not_reached!(films, ctx.visitor)

    {:ok, films} = Deployments.update_deployment(row(films), %{command_override: nil})
    assert {:ok, release} = Deployments.reconverge_release(films)
    run!(release)

    # The VPN container has a route with the same name until it is deployed as well, and
    # Traefik serves neither of two that differ.
    deploy_stack!(vpn)
    becomes!(films, ctx.visitor, {:running, "200"})
    stays!(films, ctx.visitor, {:running, "200"})
  end

  # A deploy of `changes` with a command that exits. It gives the previous container back.
  defp change_fails!(app, changes) do
    crashing = Map.put(changes, :command_override, ["sh", "-c", "sleep 1; exit 3"])
    {:ok, app} = Deployments.update_deployment(row(app), crashing)
    assert {:ok, release} = Deployments.reconverge_release(app)
    assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")
    assert %{"State" => %{"Running" => true}} = inspect!(app)
  end

  # Whether Traefik's container can connect to the app, at each address the app has: on its
  # route network, if it is on that, and then on its space's.
  defp from_traefik(app) do
    for {_network, %{"IPAddress" => "" <> _ = ip}} <-
          inspect!(app)["NetworkSettings"]["Networks"] do
      case exec!("homelab-traefik", ["wget", "-T", "3", "-qO", "/dev/null", "http://#{ip}/"]) do
        {0, _} -> :reached
        {_, _} -> :not_reached
      end
    end
  end

  test "an app behind another's network is not reached without the check it now needs", ctx do
    vpn = vpn!(ctx.space)
    films = behind!(vpn, "films", 80, exposure_mode_override: "public")

    deploy_stack!(vpn)
    becomes!(films, ctx.visitor, {:running, "200"})

    # As the API saves it, without a deploy. The VPN container is off Traefik's network
    # before the first pass looks at it.
    {:ok, films} = Deployments.update_deployment(films, %{exposure_mode_override: "private"})
    assert :ok = Deployments.unpublish_deployment(row(vpn))
    another = another_container!()
    :ok = Reconciler.sync_now(30_000)
    deploy_of_another_app!(another)
    not_reached!(films, ctx.visitor)
    refute RouteNetwork.name(vpn) in networks(vpn)
    assert alerts(films) == ["Taken off Traefik"]
    assert alerts(vpn) == []

    deploy_stack!(vpn)
    becomes!(films, ctx.visitor, {:running, "200"})
  end

  # How the settings page saves an app whose only route was removed.
  test "an app made internal without a deploy is not reached at its old name", ctx do
    app = app!(ctx.space, "inward")
    becomes!(app, ctx.visitor, {:running, "200"})
    another = another_container!()

    assert {:ok, _} =
             Deployments.update_deployment(row(app), %{
               exposure_mode_override: "service",
               domain: nil
             })

    :ok = Reconciler.sync_now(30_000)
    deploy_of_another_app!(another)
    not_reached!(app, ctx.visitor)
    refute RouteNetwork.name(app) in networks(app)
    assert alerts(app) == ["Taken off Traefik"]
  end

  # The VPN container keeps the open routes of the public app until it is deployed again.
  test "a guarded app behind another's network stays reached when a public one leaves", ctx do
    vpn = vpn!(ctx.space)
    feed = %{"host" => "series.example.test", "path_prefix" => "/feed"}

    films =
      behind!(vpn, "films", 80, exposure_mode_override: "public", additional_domains: [feed])

    series = behind!(vpn, "series", 8080, exposure_mode_override: "private")

    deploy_stack!(vpn)
    becomes!(films, ctx.visitor, {:running, "200"})
    becomes!(series, ctx.visitor, {:running, "200"})
    another = another_container!()

    leave = [
      fn -> Deployments.update_deployment(row(films), %{domain: "movies.example.test"}) end,
      fn -> Deployments.destroy_deployment(row(films)) end
    ]

    for leave <- leave do
      assert {:ok, _} = leave.()
      :ok = Reconciler.sync_now(30_000)
      deploy_of_another_app!(another)

      becomes!(series, ctx.visitor, {:running, "200"})
      stays!(series, ctx.visitor, {:running, "200"})
      assert RouteNetwork.name(vpn) in networks(vpn)
      for app <- [vpn, films, series], do: assert(alerts(app) == [])
    end
  end

  defp vpn!(space) do
    app!(
      space,
      "vpn",
      [exposure_mode: :service, command: ["sh", "-c", "sleep infinity"], ports: []],
      domain: nil
    )
  end

  # An app in the network of `vpn` that answers on `port`.
  defp behind!(vpn, slug, port, attrs) do
    config = "server { listen #{port}; location / { return 200 up; } }"

    template =
      insert(:app_template,
        slug: slug,
        image: @image,
        health_check: %{},
        ports: [%{"internal" => port, "protocol" => "tcp"}],
        command: [
          "sh",
          "-c",
          "echo '#{config}' > /etc/nginx/conf.d/default.conf; exec nginx -g 'daemon off;'"
        ],
        volumes: [],
        default_env: %{},
        resource_limits: %{}
      )

    insert(
      :deployment,
      Keyword.merge(
        [
          tenant: vpn.tenant,
          app_template: template,
          network_parent_id: vpn.id,
          domain: "#{slug}.example.test"
        ],
        attrs
      )
    )
  end

  defp deploy_stack!(member) do
    assert {:ok, release} = Deployments.redeploy_netns_stack(row(member))
    run!(release)
  end

  defp another_container!(name \\ "hiabtest-another"),
    do: start_container!(name, %{"Image" => @image})

  test "a first deploy that crashes at every start fails and leaves no container", ctx do
    app =
      insert(:deployment,
        tenant: ctx.space,
        domain: "never.example.test",
        app_template:
          insert(:app_template,
            slug: "never",
            image: @image,
            exposure_mode: :public,
            health_check: %{},
            volumes: [],
            command: ["sh", "-c", "exit 3"]
          )
      )

    assert {:ok, release} = Deployments.deploy_release(app)
    started = System.monotonic_time(:millisecond)
    assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")
    assert System.monotonic_time(:millisecond) - started < 30_000

    assert Releases.get_release(release.id).status == :rolled_back
    assert named("/containers/json?all=true&", "homelab_#{ctx.space.slug}_never") == []
    assert row(app).status != :running
  end
end
