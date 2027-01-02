defmodule HomelabWeb.DeploymentFrameTopologyTest do
  @moduledoc """
  The deployment page's frame (the context bar: crumbs, the app's name and status, the
  tabs) and its Topology tab (the header and the diagram of the space).
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  setup :set_mox_global
  setup :verify_on_exit!

  @tabs ~w(overview settings topology traffic logs environment volumes backups releases)

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    tenant = insert(:tenant, name: "Media")
    template = insert(:app_template, name: "linuxserver/plex", exposure_mode: :sso_protected)

    deployment =
      insert(:deployment,
        tenant: tenant,
        app_template: template,
        status: :running,
        domain: "plex.example.test",
        external_id: "container_frame"
      )

    {:ok, tenant: tenant, deployment: deployment}
  end

  defp open(conn, deployment, tab) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=#{tab}")
    view
  end

  describe "context bar" do
    test "crumbs lead from Apps through the deployment's space to the app", %{
      conn: conn,
      tenant: tenant,
      deployment: dep
    } do
      view = open(conn, dep, "overview")

      assert has_element?(view, "#deployment-context")
      assert has_element?(view, ~s(#deployment-crumb-apps[href="/apps"]), "Apps")

      assert has_element?(
               view,
               ~s(#deployment-crumb-space[href="/spaces/#{tenant.id}"]),
               "Media"
             )

      assert has_element?(view, "#deployment-context .hl-crumbs strong", "linuxserver/plex")
    end

    for {status, word, tone_class} <- [
          {:running, "Running", "hl-success"},
          {:pending, "Pending", "hl-warning"},
          {:deploying, "Deploying", "hl-info"},
          {:failed, "Failed", "hl-error"},
          {:removing, "Removing", "hl-error"}
        ] do
      test "a #{status} deployment's pill reads #{word}", %{conn: conn, deployment: dep} do
        dep = dep |> Ecto.Changeset.change(status: unquote(status)) |> Homelab.Repo.update!()
        view = open(conn, dep, "topology")

        assert has_element?(view, "#deployment-status.#{unquote(tone_class)}", unquote(word))
      end
    end

    test "a stopped deployment's pill is neutral", %{conn: conn, deployment: dep} do
      dep = dep |> Ecto.Changeset.change(status: :stopped) |> Homelab.Repo.update!()
      view = open(conn, dep, "topology")

      assert has_element?(view, "#deployment-status", "Stopped")

      for tone <- ~w(hl-success hl-info hl-warning hl-error) do
        refute has_element?(view, "#deployment-status.#{tone}")
      end
    end

    test "there is one tab per page and only the open one is current", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "volumes")

      for tab <- @tabs do
        assert has_element?(view, ~s(#deployment-tab-#{tab}[phx-value-tab="#{tab}"]))
      end

      assert has_element?(view, ~s(#deployment-tab-volumes[aria-current="page"]), "Volumes")

      for tab <- @tabs -- ["volumes"] do
        refute has_element?(view, ~s(#deployment-tab-#{tab}[aria-current]))
      end
    end

    test "clicking a tab switches to its panel and makes it current", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "overview")

      view |> element("#deployment-tab-topology") |> render_click()

      assert has_element?(view, "#topology-tab")
      refute has_element?(view, "#overview-tab")
      assert has_element?(view, ~s(#deployment-tab-topology[aria-current="page"]))
      refute has_element?(view, ~s(#deployment-tab-overview[aria-current]))
    end
  end

  describe "topology tab" do
    test "the header counts the apps in the deployment's space", %{
      conn: conn,
      tenant: tenant,
      deployment: dep
    } do
      view = open(conn, dep, "topology")
      assert has_element?(view, "#topology-header h1", "Topology")
      assert has_element?(view, "#topology-app-count", "1 app in Media")

      insert(:deployment, tenant: tenant, status: :running, domain: nil)
      view = open(conn, dep, "topology")
      assert has_element?(view, "#topology-app-count", "2 apps in Media")
    end

    test "the diagram has a gateway, services and infrastructure column", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "topology")

      assert has_element?(view, "#topology-graph #topology-graph-gateway")
      assert has_element?(view, "#topology-graph #topology-graph-services")
      assert has_element?(view, "#topology-graph #topology-graph-infrastructure")
      assert has_element?(view, "#topology-graph-infrastructure-empty")
    end

    test "the deployment's node shows its image, state, exposure and route", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "topology")
      node = "#topology-graph-services #topology-graph-node-dep-#{dep.id}"

      assert has_element?(view, node, "linuxserver/plex")
      assert has_element?(view, node, "testapp:latest")
      assert has_element?(view, node, "Active")
      assert has_element?(view, node, "SSO Protected")
      assert has_element?(view, node, "plex.example.test")
      refute has_element?(view, "#topology-graph-node-dep-#{dep.id}.opacity-40")
    end

    test "a LAN-only deployment's exposure reads LAN only", %{conn: conn, deployment: dep} do
      dep =
        dep
        |> Ecto.Changeset.change(exposure_mode_override: "private")
        |> Homelab.Repo.update!()

      view = open(conn, dep, "topology")

      assert has_element?(view, "#topology-graph-node-dep-#{dep.id}", "LAN only")
    end

    test "a routed space draws the gateway with its route count and no state", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "topology")
      gateway = "#topology-graph-gateway #topology-graph-node-gateway"

      assert has_element?(view, gateway, "Traefik")
      assert has_element?(view, gateway, "1 route")
      refute has_element?(view, "#{gateway} .hl-dot")
    end

    test "a space with no domains has an empty gateway column", %{conn: conn, deployment: dep} do
      dep = dep |> Ecto.Changeset.change(domain: nil) |> Homelab.Repo.update!()
      view = open(conn, dep, "topology")

      assert has_element?(view, "#topology-graph-gateway-empty")
      refute has_element?(view, "#topology-graph-node-gateway")
    end

    test "siblings are drawn faded in their columns with their own state", %{
      conn: conn,
      tenant: tenant,
      deployment: dep
    } do
      db_template = insert(:app_template, name: "postgres", image: "postgres:16-alpine")

      db =
        insert(:deployment,
          tenant: tenant,
          app_template: db_template,
          status: :stopped,
          domain: nil
        )

      view = open(conn, dep, "topology")
      node = "#topology-graph-infrastructure #topology-graph-node-dep-#{db.id}"

      assert has_element?(view, "#{node}.opacity-40", "postgres")
      assert has_element?(view, node, "Database")
      assert has_element?(view, node, "Stopped")
      refute has_element?(view, "#topology-graph-infrastructure-empty")
    end

    test "clicking a sibling's node opens that deployment", %{
      conn: conn,
      tenant: tenant,
      deployment: dep
    } do
      sibling = insert(:deployment, tenant: tenant, status: :running, domain: nil)
      view = open(conn, dep, "topology")

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> element(~s(#topology-graph-node-dep-#{sibling.id} [phx-click="navigate"]))
               |> render_click()

      assert to == "/deployments/#{sibling.id}"
    end
  end
end
