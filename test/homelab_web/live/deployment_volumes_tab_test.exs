defmodule HomelabWeb.DeploymentVolumesTabTest do
  @moduledoc """
  The Volumes tab of the deployment page: the mounts grouped into volumes and host
  folders, each row's ⋯ menu, and the editor with its kind buttons, new-volume warning
  and save bar.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments.SpecBuilder

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn ->
      {:ok, [%{name: "homelab-media-plex-music", driver: "local", labels: %{}}]}
    end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:deploy, fn _spec -> {:ok, "recreated_container"} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    tenant = insert(:tenant)

    template =
      insert(:app_template,
        name: "plex",
        slug: "plex",
        volumes: [
          %{"container_path" => "/config", "description" => "Library database"},
          %{
            "container_path" => "/music",
            "source" => "homelab-media-plex-music",
            "type" => "volume",
            "borrowed" => true,
            "read_only" => true
          },
          %{"container_path" => "/movies", "source" => "/media/Movies", "type" => "bind"}
        ]
      )

    deployment =
      insert(:deployment,
        tenant: tenant,
        app_template: template,
        status: :running,
        external_id: "container_volumes"
      )

    {:ok, tenant: tenant, deployment: deployment}
  end

  defp open(conn, deployment) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=volumes")
    view
  end

  defp config_name(tenant), do: SpecBuilder.volume_name(tenant.slug, "plex", "/config")

  describe "the list" do
    test "counts the mounts in the header", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      assert has_element?(view, "#volumes-header h1", "Volumes")
      assert has_element?(view, "#volumes-header", "3 mounts")
      assert has_element?(view, "#volumes-header #volumes-edit")
      assert has_element?(view, "#volumes-header #volumes-add")
    end

    test "groups named volumes and host folders", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      assert has_element?(view, "#volumes-table #volumes-named-list #volume-mount-0", "/config")
      assert has_element?(view, "#volumes-named-list #volume-mount-1", "/music")
      assert has_element?(view, "#volumes-table #volumes-folders-list #volume-mount-2", "/movies")
      refute has_element?(view, "#volumes-folders-list #volume-mount-0")
      refute has_element?(view, "#volumes-named-list #volume-mount-2")
      refute has_element?(view, "#volumes-empty")
    end

    test "says what each row mounts", %{conn: conn, deployment: dep, tenant: tenant} do
      view = open(conn, dep)

      assert has_element?(view, "#volume-mount-0 .hl-item-sub", config_name(tenant))
      assert has_element?(view, "#volume-mount-0 .hl-item-sub", "Library database")

      assert has_element?(view, "#volume-mount-1 .hl-item-sub", "homelab-media-plex-music")
      assert has_element?(view, "#volume-mount-1 .hl-item-sub", "Owned by another app")
      assert has_element?(view, "#volume-mount-1 .hl-item-sub", "read-only")
      refute has_element?(view, "#volume-mount-0 .hl-item-sub", "read-only")

      assert has_element?(view, "#volume-mount-2 .hl-item-sub", "/media/Movies")
    end

    test "leaves out a group with no mounts", %{conn: conn, tenant: tenant} do
      template = insert(:app_template, volumes: [%{"container_path" => "/data"}])
      dep = insert(:deployment, tenant: tenant, app_template: template)

      view = open(conn, dep)

      assert has_element?(view, "#volumes-named")
      refute has_element?(view, "#volumes-folders")
      assert has_element?(view, "#volumes-header", "1 mount")
    end

    test "shows the empty state when nothing is mounted", %{conn: conn, tenant: tenant} do
      template = insert(:app_template, volumes: [])
      dep = insert(:deployment, tenant: tenant, app_template: template)

      view = open(conn, dep)

      assert has_element?(view, "#volumes-empty")
      assert has_element?(view, "#volumes-header", "0 mounts")
      refute has_element?(view, "#volumes-table")
    end

    test "each row's menu edits and, last and in red, detaches", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      assert has_element?(view, "#volume-mount-1-menu-button[aria-label='Actions for /music']")
      assert has_element?(view, "#volume-mount-1-menu-menu #volume-mount-1-edit", "Edit mount…")

      assert has_element?(
               view,
               "#volume-mount-1-menu-menu hr + #volume-mount-1-detach[data-danger]",
               "Detach from plex…"
             )
    end
  end

  describe "menu actions" do
    test "Edit mount opens the editor", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      view |> element("#volume-mount-1-edit") |> render_click()

      assert has_element?(view, "#volumes-form #volume-row-1")
      refute has_element?(view, "#volumes-table")
    end

    test "Detach opens the editor without that row, and saving detaches it", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep)

      view |> element("#volume-mount-1-detach") |> render_click()

      assert has_element?(view, "#volume-row-0 #volume-row-0-path[value='/config']")
      assert has_element?(view, "#volume-row-1 #volume-row-1-path[value='/movies']")
      refute has_element?(view, "#volume-row-2")
      assert has_element?(view, "#volumes-savebar", "Detach /music")

      view |> form("#volumes-form") |> render_submit()

      paths =
        Enum.map(
          Homelab.Deployments.get_deployment!(dep.id).volumes_override,
          & &1["container_path"]
        )

      assert paths == ["/config", "/movies"]
    end

    test "Add mount opens the editor with a new managed row", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      view |> element("#volumes-add") |> render_click()

      assert has_element?(view, "#volume-row-3", "New mount")

      assert has_element?(
               view,
               ~s(#volume-row-3 input[name="volumes[3][kind]"][value="managed"][checked])
             )

      assert has_element?(view, "#volumes-savebar", "New mount")
    end
  end

  describe "the editor" do
    setup %{conn: conn, deployment: dep} do
      view = open(conn, dep)
      view |> element("#volumes-edit") |> render_click()
      {:ok, view: view}
    end

    test "draws each row's kind as buttons with the current one filled", %{view: view} do
      assert has_element?(view, "#volume-row-0-kind-managed.hl-primary")
      refute has_element?(view, "#volume-row-0-kind-shared.hl-primary")
      assert has_element?(view, "#volume-row-1-kind-shared.hl-primary")
      assert has_element?(view, "#volume-row-2-kind-bind.hl-primary")
    end

    test "shows the field each kind names its source with", %{view: view, tenant: tenant} do
      assert has_element?(view, "#volume-row-0-name", config_name(tenant))
      assert has_element?(view, "select#volume-row-1-source")
      assert has_element?(view, "input#volume-row-2-source[value='/media/Movies']")
      assert has_element?(view, "#volume-row-0-description")
      assert has_element?(view, "#volume-row-2-description")
    end

    test "switching the kind swaps the source field", %{view: view} do
      view
      |> form("#volumes-form", volumes: %{"0" => %{"kind" => "shared"}})
      |> render_change()

      assert has_element?(view, "#volume-row-0-kind-shared.hl-primary")
      assert has_element?(view, "select#volume-row-0-source")
      refute has_element?(view, "#volume-row-0-name")
    end

    test "the read-only switch follows the row", %{view: view} do
      assert has_element?(view, "#volume-row-1-read-only[checked]")
      assert has_element?(view, "#volume-row-1 .hl-switch[aria-checked='true']")
      refute has_element?(view, "#volume-row-0-read-only[checked]")

      view
      |> form("#volumes-form", volumes: %{"1" => %{"read_only" => "false"}})
      |> render_change()

      refute has_element?(view, "#volume-row-1-read-only[checked]")
      assert has_element?(view, "#volume-row-1 .hl-switch[aria-checked='false']")
      assert has_element?(view, "#volumes-savebar", "Edit /music")
    end

    test "has no save bar until something changes", %{view: view} do
      refute has_element?(view, "#volumes-savebar")
      assert has_element?(view, "#volumes-cancel")

      view
      |> form("#volumes-form", volumes: %{"0" => %{"description" => "Metadata"}})
      |> render_change()

      assert has_element?(view, "#volumes-savebar", "1 unsaved change")
      assert has_element?(view, "#volumes-savebar", "Edit /config")
      assert has_element?(view, "#volumes-savebar #volumes-discard")
      assert has_element?(view, "#volumes-savebar #volumes-save")
    end

    test "warns that a managed volume's new mount path gets a new, empty volume", %{
      view: view,
      tenant: tenant
    } do
      refute has_element?(view, "#volume-row-0-new-volume")

      view
      |> form("#volumes-form", volumes: %{"0" => %{"container_path" => "/library"}})
      |> render_change()

      library = SpecBuilder.volume_name(tenant.slug, "plex", "/library")

      assert has_element?(view, "#volume-row-0-new-volume", "plex gets a new, empty volume")
      assert has_element?(view, "#volume-row-0-new-volume", library)
      assert has_element?(view, "#volume-row-0-new-volume", config_name(tenant))
      assert has_element?(view, "#volumes-savebar", "Detach /config")
      assert has_element?(view, "#volumes-savebar", "Mount /library")
    end

    test "does not warn about a shared volume or a folder", %{view: view} do
      view
      |> form("#volumes-form",
        volumes: %{
          "1" => %{"container_path" => "/tunes"},
          "2" => %{"container_path" => "/films"}
        }
      )
      |> render_change()

      refute has_element?(view, "#volume-row-1-new-volume")
      refute has_element?(view, "#volume-row-2-new-volume")
    end

    test "detaching a row removes it from the edit", %{view: view} do
      assert has_element?(view, "#volume-row-0-menu-menu hr + #volume-row-0-detach[data-danger]")

      view |> element("#volume-row-0-detach") |> render_click()

      assert has_element?(view, "#volume-row-0-path[value='/music']")
      refute has_element?(view, "#volume-row-2")
      assert has_element?(view, "#volumes-savebar", "Detach /config")
    end

    test "with every row detached, says what saving does", %{view: view} do
      for _ <- 1..3, do: view |> element("#volume-row-0-detach") |> render_click()

      assert has_element?(view, "#volumes-edit-empty")
      assert has_element?(view, "#volumes-savebar", "3 unsaved changes")
    end

    test "Discard leaves the editor", %{view: view} do
      view
      |> form("#volumes-form", volumes: %{"0" => %{"description" => "Metadata"}})
      |> render_change()

      view |> element("#volumes-discard") |> render_click()

      refute has_element?(view, "#volumes-form")
      assert has_element?(view, "#volumes-table")
    end

    test "saving stores the edit", %{view: view, deployment: dep} do
      view
      |> form("#volumes-form", volumes: %{"0" => %{"description" => "Metadata"}})
      |> render_submit()

      [config | _] = Homelab.Deployments.get_deployment!(dep.id).volumes_override
      assert config["description"] == "Metadata"
      refute has_element?(view, "#volumes-form")
    end
  end

  describe "a host that reports no volumes" do
    test "warns that a shared volume can only keep its own name", %{conn: conn, deployment: dep} do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)

      view = open(conn, dep)
      view |> element("#volumes-edit") |> render_click()

      assert has_element?(view, "#volumes-none-reported")

      assert has_element?(
               view,
               "#volume-row-1-source option[value='homelab-media-plex-music'][selected]"
             )
    end
  end
end
