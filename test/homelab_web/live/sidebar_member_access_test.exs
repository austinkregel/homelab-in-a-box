defmodule HomelabWeb.SidebarMemberAccessTest do
  @moduledoc """
  The sidebar is on every page a member can open, and some of its destinations are for
  administrators only. A member is not offered a link the router would refuse them: the
  sidebar leaves out the admin pages and shows each space as a row that is not a link.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    {:ok, space: insert(:tenant, name: "Media", slug: "media")}
  end

  @refused "That area is restricted to administrators."
  @admin_paths ~w(/apps /catalog /workbench /deploy/new /containers /storage /spaces /settings)
  @member_paths ~w(/ /domains /backups /telemetry /activity)

  describe "a member" do
    setup %{conn: conn} do
      {:ok, conn: log_in_user(conn, insert(:user, role: :member))}
    end

    test "is refused every admin destination and the space page", %{conn: conn, space: space} do
      for path <- @admin_paths ++ ["/spaces/#{space.id}"] do
        assert {:error, {:redirect, %{to: "/", flash: %{"error" => @refused}}}} =
                 live(conn, path),
               "#{path} was not refused"
      end
    end

    test "is offered the destinations a member can open", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/activity")

      for path <- @member_paths do
        assert has_element?(view, ~s(#app-sidebar a.hl-nav[href="#{path}"])), "no link to #{path}"
      end
    end

    test "is not offered a link to an admin destination", %{conn: conn, space: space} do
      {:ok, view, _html} = live(conn, ~p"/activity")

      for path <- @admin_paths ++ ["/spaces/#{space.id}"] do
        refute has_element?(view, ~s(#app-sidebar a[href="#{path}"])), "offered #{path}"
      end
    end

    test "sees each space as a row that is not a link", %{conn: conn, space: space} do
      {:ok, view, _html} = live(conn, ~p"/activity")

      assert has_element?(view, "#sidebar-nav #sidebar-spaces", "Spaces")
      refute has_element?(view, "#sidebar-nav a#sidebar-spaces")
      assert has_element?(view, "#sidebar-nav #sidebar-space-#{space.id}", "Media")
      refute has_element?(view, "#sidebar-nav a#sidebar-space-#{space.id}")
    end
  end

  describe "an administrator" do
    test "is offered every destination, the spaces page and each space", %{
      conn: conn,
      space: space
    } do
      {:ok, view, _html} = live(conn, ~p"/catalog")

      for path <- List.delete(@admin_paths, "/spaces") ++ @member_paths do
        assert has_element?(view, ~s(#app-sidebar a.hl-nav[href="#{path}"])), "no link to #{path}"
      end

      assert has_element?(view, ~s(#sidebar-nav a#sidebar-spaces[href="/spaces"]))

      assert has_element?(
               view,
               ~s(#sidebar-nav a#sidebar-space-#{space.id}[href="/spaces/#{space.id}"]),
               "Media"
             )
    end
  end
end
