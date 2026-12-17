defmodule HomelabWeb.CatalogMemberAccessTest do
  @moduledoc """
  The Catalog ends in running a container image, like New Deployment and the Workbench:
  opening a result creates an app template, Custom creates one, and Deploy starts a
  container. It is an administrator's page. A member is refused at the route and is not
  offered a link to it.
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

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    :ok
  end

  describe "a member" do
    setup %{conn: conn} do
      {:ok, conn: log_in_user(conn, insert(:user, role: :member))}
    end

    test "is refused the Catalog, with or without a template to deploy", %{conn: conn} do
      template = insert(:app_template)

      for path <- [~p"/catalog", ~p"/catalog?template=#{template.id}"] do
        assert {:error, {:redirect, %{to: "/", flash: %{"error" => @refused}}}} =
                 live(conn, path),
               "#{path} was not refused"
      end
    end

    test "is not offered the Catalog in the sidebar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/activity")

      refute has_element?(view, ~s(#app-sidebar a[href="/catalog"]))
    end

    test "is not offered Browse the catalog on an empty Dashboard", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#dashboard-deployments-empty")
      refute has_element?(view, "#dashboard-browse-catalog")
    end
  end

  describe "an administrator" do
    test "opens the Catalog and is offered it in the sidebar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      assert has_element?(view, "#catalog-header")
      assert has_element?(view, ~s(#app-sidebar a.hl-nav[href="/catalog"]))
    end

    test "is offered Browse the catalog on an empty Dashboard", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, ~s(a#dashboard-browse-catalog[href="/catalog"]))
    end
  end
end
