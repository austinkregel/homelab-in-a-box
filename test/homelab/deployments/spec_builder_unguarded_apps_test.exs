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
    assert unguarded(app, labels) == []

    for {key, _name} <- routers do
      assert unguarded(app, Map.delete(labels, key)) == [app.id]
    end
  end

  test "a check named on a route but defined nowhere is no check" do
    app = app!(exposure_mode_override: "private")

    labels =
      app
      |> DeployedLabels.of()
      |> Map.reject(fn {key, _} -> String.contains?(key, "ipallowlist") end)

    assert unguarded(app, labels) == [app.id]
  end

  test "a container still routed at the app's previous name counts as the app's" do
    app = app!([])
    labels = DeployedLabels.of(app)

    app = change!(app, domain: "docs.example.test", exposure_mode_override: "sso_protected")

    assert unguarded(app, labels) == [app.id]
  end

  test "a container with no route serves nothing" do
    app = app!(domain: nil)
    labels = DeployedLabels.of(app)

    app = change!(app, domain: "wiki.example.test", exposure_mode_override: "sso_protected")

    assert unguarded(app, labels) == []
  end

  test "of the apps behind a VPN container, the ones without their check" do
    vpn = app!(domain: nil, exposure_mode_override: "service")

    [open, lan, sso] =
      for {name, mode} <- [films: "public", music: "private", series: "sso_protected"] do
        app!(
          domain: "#{name}.example.test",
          exposure_mode_override: mode,
          tenant: vpn.tenant,
          network_parent_id: vpn.id
        )
      end

    labels = DeployedLabels.of(vpn)
    assert unguarded(vpn, labels) == []

    change!(open, exposure_mode_override: "private")
    change!(lan, exposure_mode_override: "service")
    assert unguarded(vpn, labels) == [open.id, lan.id]

    change!(sso, exposure_mode_override: "public")
    assert unguarded(vpn, labels) == [open.id, lan.id]
  end
end
