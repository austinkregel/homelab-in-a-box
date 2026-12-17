defmodule HomelabWeb.DashboardMemberAccessTest do
  @moduledoc """
  The Dashboard is open to members, but some pages it links to are for administrators
  only, and creating a space is an administrator's action. A member is not offered a link
  the router would refuse them, nor the New space control, and the server refuses a
  space it is sent by a member.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Tenants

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

    deployment = insert(:deployment, status: :running)
    {:ok, space: deployment.tenant}
  end

  @refused "That area is restricted to administrators."
  @space_refused "Only an administrator can create a space."
  @new_space %{"tenant" => %{"name" => "Members Only", "slug" => "members-only"}}

  describe "a member" do
    setup %{conn: conn} do
      {:ok, conn: log_in_user(conn, insert(:user, role: :member))}
    end

    test "is refused the pages behind Deploy app, All apps and each space", %{
      conn: conn,
      space: space
    } do
      for path <- [~p"/deploy/new", ~p"/apps", ~p"/spaces/#{space.id}"] do
        assert {:error, {:redirect, %{to: "/", flash: %{"error" => @refused}}}} =
                 live(conn, path)
      end
    end

    test "is not offered Deploy app or All apps", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#dashboard-deployments-list")
      assert has_element?(view, "#dashboard-telemetry[href='/telemetry']")
      refute has_element?(view, "#dashboard-deploy")
      refute has_element?(view, "#dashboard-all-apps")
    end

    test "sees each space as a row that is not a link", %{conn: conn, space: space} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#dashboard-space-#{space.id}", space.name)
      refute has_element?(view, "a#dashboard-space-#{space.id}")
      refute has_element?(view, "#dashboard-spaces-list a")
    end

    test "is not offered New space", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      refute has_element?(view, "#dashboard-new-space")
      refute has_element?(view, "#create-space-modal")
    end

    test "is not offered Create your first space when there is none", %{conn: conn} do
      Homelab.Repo.delete_all(Homelab.Deployments.Deployment)
      Homelab.Repo.delete_all(Homelab.Tenants.Tenant)

      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#dashboard-spaces-empty")
      refute has_element?(view, "#dashboard-first-space")
    end

    test "is refused a space sent to the server, and none is created", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      before = length(Tenants.list_tenants())

      render_hook(view, "save_space", @new_space)

      refute Enum.any?(Tenants.list_tenants(), &(&1.slug == "members-only"))
      assert length(Tenants.list_tenants()) == before
      assert has_element?(view, "#flash-error", @space_refused)
    end

    test "is refused the create-space dialog and its form events", %{conn: conn} do
      for {event, params} <- [
            {"open_create_space", %{}},
            {"validate_space", @new_space},
            {"generate_slug", %{"value" => "Members Only"}}
          ] do
        {:ok, view, _html} = live(conn, ~p"/")
        render_hook(view, event, params)

        assert has_element?(view, "#flash-error", @space_refused), "#{event} was not refused"
        refute has_element?(view, "#create-space-modal")
      end
    end
  end

  describe "an administrator" do
    test "is offered Deploy app, All apps and a link to each space", %{conn: conn, space: space} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "a#dashboard-deploy[href='/deploy/new']")
      assert has_element?(view, "a#dashboard-all-apps[href='/apps']")
      assert has_element?(view, "a#dashboard-space-#{space.id}[href='/spaces/#{space.id}']")
    end

    test "creates a space from New space", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("#dashboard-new-space") |> render_click()
      assert has_element?(view, "#create-space-modal")

      view |> form("#create-space-form", @new_space) |> render_submit()

      refute has_element?(view, "#create-space-modal")
      assert has_element?(view, "#flash-info", "Space created successfully!")
      assert Enum.any?(Tenants.list_tenants(), &(&1.slug == "members-only"))
    end

    test "is offered Create your first space when there is none", %{conn: conn} do
      Homelab.Repo.delete_all(Homelab.Deployments.Deployment)
      Homelab.Repo.delete_all(Homelab.Tenants.Tenant)

      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#dashboard-first-space[phx-click=open_create_space]")
    end
  end
end
