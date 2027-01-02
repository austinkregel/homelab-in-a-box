defmodule Homelab.Deployments.SpecBuilderUnguardedAppsTest do
  @moduledoc """
  Which apps a container would serve without the check their access mode asks for, read
  from the labels `SpecBuilder.build/1` gave it when it was deployed.
  """
  use Homelab.DataCase, async: true

  import Homelab.Factory

  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Repo
  alias Homelab.Test.DeployedLabels

  defp app!(attrs) do
    insert(
      :deployment,
      Keyword.merge(
        [
          exposure_mode_override: "public",
          domain: "wiki.example.test",
          external_id: "c-#{System.unique_integer([:positive])}"
        ],
        attrs
      )
    )
  end

  defp change!(app, attrs), do: app |> Ecto.Changeset.change(attrs) |> Repo.update!()

  defp unguarded(app, labels),
    do: app |> SpecBuilder.unguarded_apps(labels) |> Enum.map(& &1.id)

  # The labels as every release up to v0.1.0-rc.7 wrote them, which did not say whose a
  # router is.
  defp before_owners(labels),
    do: Map.reject(labels, fn {key, _} -> String.starts_with?(key, "homelab-router.") end)

  # A container of this release, and one of a release before it.
  defp both(labels), do: [labels, before_owners(labels)]

  test "each router says which deployment it is for" do
    vpn = app!(domain: "vpn.example.test")

    films =
      app!(
        domain: "films.example.test",
        network_parent_id: vpn.id,
        tenant: vpn.tenant,
        extra_routes: [%{"path_prefix" => "/ws", "port" => 6001}],
        additional_domains: [%{"host" => "docs.example.test"}]
      )

    owners = for {"homelab-router." <> name, id} <- DeployedLabels.of(vpn), do: {name, id}

    assert Enum.sort(owners) == [
             {"docs-example-test", "#{films.id}"},
             {"films-example-test", "#{films.id}"},
             {"films-example-test-ws", "#{films.id}"},
             {"vpn-example-test", "#{vpn.id}"}
           ]
  end

  test "each route of an app has to have its check" do
    app =
      app!(
        exposure_mode_override: "sso_protected",
        extra_routes: [%{"path_prefix" => "/ws", "port" => 6001}],
        additional_domains: [
          %{"host" => "docs.example.test"},
          %{"host" => "example.test", "path_prefix" => "/.well-known/wiki"}
        ]
      )

    labels = DeployedLabels.of(app)
    routers = for {key, name} <- labels, String.ends_with?(key, ".middlewares"), do: {key, name}
    assert length(routers) == 4

    for labels <- both(labels) do
      assert unguarded(app, labels) == []

      for {key, _name} <- routers do
        assert unguarded(app, Map.delete(labels, key)) == [app.id]
      end
    end
  end

  test "a check named on a route but defined nowhere is no check" do
    app = app!(exposure_mode_override: "private")

    labels =
      app
      |> DeployedLabels.of()
      |> Map.reject(fn {key, _} -> String.contains?(key, "ipallowlist") end)

    for labels <- both(labels), do: assert(unguarded(app, labels) == [app.id])
  end

  test "every route of a container that serves one app is that app's, whatever was changed" do
    changes = [
      [exposure_mode_override: "sso_protected"],
      [exposure_mode_override: "private", domain: "docs.example.test"],
      [exposure_mode_override: "private", routed_port: 9000],
      [exposure_mode_override: "sso_protected", routed_port: 9000, domain: "docs.example.test"],
      [exposure_mode_override: "service", routed_port: 9000, domain: nil]
    ]

    for change <- changes do
      app = app!(routed_port: 8080)
      labels = DeployedLabels.of(app)
      app = change!(app, change)

      for labels <- both(labels) do
        assert {change, unguarded(app, labels)} == {change, [app.id]}
      end

      Repo.delete!(app)
    end
  end

  test "a container with no route serves nothing" do
    app = app!(domain: nil)
    labels = DeployedLabels.of(app)

    app = change!(app, domain: "wiki.example.test", exposure_mode_override: "sso_protected")

    assert unguarded(app, labels) == []
  end

  # Releases v0.0.24 to v0.0.34 wrote no check on the route of a path.
  test "a path's route without its check is found on a container of its own and a shared one" do
    path = [extra_routes: [%{"path_prefix" => "/ws", "port" => 6001}]]
    app = app!([exposure_mode_override: "sso_protected"] ++ path)

    {vpn, %{films: films}} =
      stack!(films: {"private", 7878, path}, series: {"public", 8989, []})

    for {container, app, router} <- [
          {app, app, "wiki-example-test-ws"},
          {vpn, films, "films-example-test-ws"}
        ] do
      labels =
        container
        |> DeployedLabels.of()
        |> before_owners()
        |> Map.delete("traefik.http.routers.#{router}.middlewares")

      assert unguarded(container, labels) == [app.id]
    end
  end

  # Releases before v0.0.24. Traefik gives a router that names no service the workload's
  # only one.
  test "a router that names no service is read as sending to the only one" do
    app = app!(exposure_mode_override: "private")

    labels =
      app
      |> DeployedLabels.of()
      |> before_owners()
      |> Map.delete("traefik.http.routers.wiki-example-test.service")

    assert unguarded(app, labels) == []

    app = change!(app, exposure_mode_override: "sso_protected")
    assert unguarded(app, labels) == [app.id]
  end

  describe "behind a VPN container, which carries the routes of the apps in its network" do
    @films_and_guarded [
      films: {"public", 7878, []},
      music: {"private", 8686, []},
      series: {"sso_protected", 8989, []}
    ]
    @own_page [domain: "vpn.example.test", exposure_mode_override: "sso_protected"]
    @feed [additional_domains: [%{"host" => "series.example.test", "path_prefix" => "/feed"}]]

    # What was changed without a deploy, and which apps are then served without their check:
    # `now` of a container of this release, `before` of one of a release before it, where an
    # open route that may be another app's is left alone. {name, VPN container, apps,
    # change, now, before}
    @changes [
      {"nothing", [], @films_and_guarded, :none, [], []},
      {"the public app deleted", [], @films_and_guarded, :delete, [], []},
      {"the public app moved out", [], @films_and_guarded, [network_parent_id: nil], [], []},
      {"the public app renamed", [], @films_and_guarded, [domain: "a.example.test"], [], []},
      {"the public app's domain removed", [], @films_and_guarded, [domain: nil], [], []},
      {"the public app deleted, one guarded left", [],
       Keyword.take(@films_and_guarded, [:films, :series]), :delete, [], []},
      {"the only app deleted, a guarded page of the VPN container left", @own_page,
       Keyword.take(@films_and_guarded, [:films]), :delete, [], []},
      {"the only app moved out, a guarded page of the VPN container left", @own_page,
       Keyword.take(@films_and_guarded, [:films]), [network_parent_id: nil], [], []},
      {"the public app on a path of a guarded one's name", [],
       [films: {"public", 7878, @feed}, series: {"sso_protected", 8989, []}], :none, [], []},
      {"the public app on a path of a guarded one's name deleted", [],
       [films: {"public", 7878, @feed}, series: {"sso_protected", 8989, []}], :delete, [], []},
      {"the public app on a path of the VPN container's guarded page", @own_page,
       [
         films:
           {"public", 7878,
            [additional_domains: [%{"host" => "vpn.example.test", "path_prefix" => "/api"}]]}
       ], :none, [], []},
      {"the VPN container's name for the port of an app without one",
       @own_page ++ [additional_domains: [%{"host" => "films.example.test", "port" => 7878}]],
       [films: {"service", 7878, [domain: nil]}], :none, [], []},
      {"a public app on port 80 beside a guarded one that declares none", [],
       [films: {"public", 80, []}, series: {"sso_protected", nil, []}], :none, [], []},
      {"given a check", [], @films_and_guarded, [exposure_mode_override: "sso_protected"],
       [:films], [:films]},
      {"given a check and renamed", [], @films_and_guarded,
       [exposure_mode_override: "private", domain: "a.example.test"], [:films], []},
      {"given a check and another port", [], @films_and_guarded,
       [exposure_mode_override: "private", routed_port: 7000], [:films], []},
      {"given a check, renamed, and another port", [], @films_and_guarded,
       [exposure_mode_override: "sso_protected", domain: "a.example.test", routed_port: 7000],
       [:films], []},
      {"made internal", [], @films_and_guarded, [exposure_mode_override: "service"], [:films],
       [:films]},
      {"made internal, its name and port the VPN container's now",
       @own_page ++ [additional_domains: [%{"host" => "films.example.test", "port" => 7878}]],
       [films: {"service", 7878, []}], :none, [], []},
      {"made internal, its domain removed", [], @films_and_guarded,
       [exposure_mode_override: "service", domain: nil], [:films], []},
      {"made internal, its domain removed, its port reset", [], @films_and_guarded,
       [exposure_mode_override: "service", domain: nil, routed_port: 7000], [:films], []}
    ]

    for {{name, own, apps, change, now, before}, index} <- Enum.with_index(@changes) do
      @tag change: {own, apps, change, now, before}
      test "#{index}. #{name}", %{change: {own, apps, change, now, before}} do
        {vpn, apps} = stack!(own, apps)
        labels = DeployedLabels.of(vpn)

        case change do
          :none -> :ok
          :delete -> Repo.delete!(apps.films)
          attrs -> change!(apps.films, attrs)
        end

        assert unguarded(vpn, labels) == Enum.map(now, &apps[&1].id)
        assert unguarded(vpn, before_owners(labels)) == Enum.map(before, &apps[&1].id)
      end
    end

    test "a name taken over from an app that was deleted is not the new app's route" do
      {vpn, apps} = stack!(@films_and_guarded)
      labels = DeployedLabels.of(vpn)
      Repo.delete!(apps.films)
      change!(apps.series, domain: "films.example.test")

      for labels <- both(labels), do: assert(unguarded(vpn, labels) == [])
    end

    test "an open route stays the app's when a public app takes its name" do
      {vpn, apps} = stack!(@films_and_guarded)
      labels = DeployedLabels.of(vpn)
      change!(apps.films, domain: "a.example.test", exposure_mode_override: "sso_protected")
      change!(apps.music, domain: "films.example.test", exposure_mode_override: "public")

      assert unguarded(vpn, labels) == [apps.films.id]
      assert unguarded(vpn, before_owners(labels)) == []
    end

    # It has the name and port of the deleted one, whose open route is still there.
    test "an app that has no container yet is not served" do
      {vpn, apps} = stack!(@films_and_guarded)
      labels = DeployedLabels.of(vpn)
      Repo.delete!(apps.films)
      behind!(vpn, :films, "sso_protected", 7878, external_id: nil)

      for labels <- both(labels), do: assert(unguarded(vpn, labels) == [])
    end
  end

  # `apps` are name: {access mode, port, further attributes}.
  defp stack!(vpn_attrs \\ [], apps) do
    vpn = app!(Keyword.merge([domain: nil, exposure_mode_override: "service"], vpn_attrs))

    {vpn,
     Map.new(apps, fn {name, {mode, port, attrs}} ->
       {name, behind!(vpn, name, mode, port, attrs)}
     end)}
  end

  defp behind!(vpn, name, mode, port, attrs) do
    ports = if port, do: [%{"internal" => to_string(port)}], else: []

    app!(
      Keyword.merge(
        [
          domain: "#{name}.example.test",
          exposure_mode_override: mode,
          app_template: insert(:app_template, ports: ports),
          tenant: vpn.tenant,
          network_parent_id: vpn.id
        ],
        attrs
      )
    )
  end

  test "nothing a deploy builds lacks a check, with one, two or four apps in one network" do
    modes = ["public", "sso_protected", "private", "service"]

    everything = fn name, port ->
      [
        extra_routes: [%{"path_prefix" => "/ws", "port" => port + 1}],
        additional_domains: [
          %{"host" => "#{name}-too.example.test"},
          %{"host" => "shared.example.test", "path_prefix" => "/#{name}"}
        ]
      ]
    end

    stacks =
      for(mode <- modes, do: [mode]) ++
        for(one <- modes, two <- modes, do: [one, two]) ++
        for shift <- 0..3, do: Enum.map(0..3, &Enum.at(modes, rem(&1 + shift, 4)))

    for own <- [nil | modes], stack <- stacks, attrs <- [fn _, _ -> [] end, everything] do
      vpn_attrs =
        if own do
          [domain: "vpn.example.test", exposure_mode_override: own, routed_port: 8000] ++
            attrs.("vpn", 8000)
        else
          []
        end

      apps =
        for {mode, index} <- Enum.with_index(stack) do
          name = "app#{index}"
          {name, {mode, 9000 + 10 * index, attrs.(name, 9000 + 10 * index)}}
        end

      {vpn, _apps} = stack!(vpn_attrs, apps)

      for labels <- both(DeployedLabels.of(vpn)),
          do: assert({own, stack, unguarded(vpn, labels)} == {own, stack, []})

      Repo.delete_all(Homelab.Deployments.Deployment)
    end
  end
end
