defmodule HomelabWeb.DeploymentCrumbsMemberAccessTest do
  @moduledoc """
  The deployment page's crumbs lead to Apps and to the deployment's space, both behind the
  router's admin pipeline. A member can open the deployment but would be refused either
  destination, so a member sees both crumbs as text; an administrator sees both as links.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  setup :set_mox_global
  setup :verify_on_exit!

  @refused "That area is restricted to administrators."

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
    template = insert(:app_template, name: "linuxserver/plex")

    deployment =
      insert(:deployment,
        tenant: tenant,
        app_template: template,
        status: :running,
        external_id: "container_crumbs"
      )

    {:ok, tenant: tenant, deployment: deployment}
  end

  describe "a member" do
    setup %{conn: conn} do
      {:ok, conn: log_in_user(conn, insert(:user, role: :member))}
    end

    test "is refused the pages the crumbs name", %{conn: conn, tenant: tenant} do
      for path <- ["/apps", "/spaces/#{tenant.id}"] do
        assert {:error, {:redirect, %{to: "/", flash: %{"error" => @refused}}}} =
                 live(conn, path),
               "#{path} was not refused"
      end
    end

    test "sees the crumbs as text, with no link to an admin page", %{
      conn: conn,
      tenant: tenant,
      deployment: dep
    } do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      assert has_element?(view, "#deployment-context .hl-crumbs > #deployment-crumb-apps", "Apps")

      assert has_element?(
               view,
               "#deployment-context .hl-crumbs > #deployment-crumb-space",
               "Media"
             )

      refute has_element?(view, "#deployment-context a#deployment-crumb-apps")
      refute has_element?(view, "#deployment-context a#deployment-crumb-space")
      refute has_element?(view, ~s(#deployment-context a[href="/apps"]))
      refute has_element?(view, ~s(#deployment-context a[href="/spaces/#{tenant.id}"]))
      refute has_element?(view, "#deployment-context .hl-crumbs a")
      assert has_element?(view, "#deployment-context .hl-crumbs strong", "linuxserver/plex")
    end
  end

  describe "an administrator" do
    test "sees each crumb as a link to its page", %{conn: conn, tenant: tenant, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      assert has_element?(view, ~s(#deployment-context a#deployment-crumb-apps[href="/apps"]))

      assert has_element?(
               view,
               ~s(#deployment-context a#deployment-crumb-space[href="/spaces/#{tenant.id}"]),
               "Media"
             )
    end
  end
end
