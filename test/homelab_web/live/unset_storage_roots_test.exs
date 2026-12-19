defmodule HomelabWeb.UnsetStorageRootsTest do
  @moduledoc """
  A containerized install starts with neither the adoption root nor the managed root
  configured. The Storage and Containers pages open anyway, say the root is not set, and
  still show everything that does not depend on it.
  """

  use HomelabWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest
  import Homelab.Factory

  alias Homelab.Settings
  alias Homelab.Storage

  setup :set_mox_global

  setup do
    previous =
      for key <- [:adoption_root, :managed_root, :containerized, :docker_client],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.delete_env(:homelab, :adoption_root)
    Application.delete_env(:homelab, :managed_root)
    Application.put_env(:homelab, :containerized, true)
    evict_roots()

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:homelab, key, value)
          :error -> Application.delete_env(:homelab, key)
        end
      end

      evict_roots()
    end)

    :ok
  end

  defp evict_roots,
    do: Enum.each(~w(adoption_root managed_root storage_mount_roots), &Settings.evict/1)

  defp mount_folder(source) do
    insert(:deployment,
      tenant: insert(:tenant),
      app_template: insert(:app_template, volumes: []),
      volumes_override: [
        %{"container_path" => "/media", "type" => "bind", "source" => source}
      ]
    )
  end

  defp stub_daemon(containers) do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/containers/json" <> _query, _opts ->
        {:ok, Enum.map(containers, &%{"Id" => &1["Id"]})}

      "/containers/" <> rest, _opts ->
        [id | _] = String.split(rest, "/")
        {:ok, Enum.find(containers, &(&1["Id"] == id))}
    end)
  end

  defp container(id, name, labels) do
    %{
      "Id" => id,
      "Name" => "/" <> name,
      "State" => %{"Status" => "running"},
      "Config" => %{"Image" => "example:latest", "Labels" => labels},
      "HostConfig" => %{"RestartPolicy" => %{"Name" => "unless-stopped"}},
      "Mounts" => [
        %{
          "Type" => "bind",
          "Source" => "/srv/homelab/#{name}",
          "Destination" => "/config",
          "RW" => true
        }
      ]
    }
  end

  describe "Storage" do
    setup do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)
      :ok
    end

    test "opens and lists both built-in roots as not set", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/storage?tab=mounts")

      assert has_element?(view, "#mount-root-0", "Adoption root")
      assert has_element?(view, "#mount-root-0", "Not set")
      assert has_element?(view, "#mount-root-1", "Managed root")
      assert has_element?(view, "#mount-root-1", "Not set")
    end

    test "shows the configured root beside the unset one", %{conn: conn} do
      Application.put_env(:homelab, :managed_root, "/mnt/tank/managed")

      {:ok, view, _html} = live(conn, ~p"/storage?tab=mounts")

      assert has_element?(view, "#mount-root-0", "Not set")
      assert has_element?(view, "#mount-root-1", "/mnt/tank/managed")
      refute has_element?(view, "#mount-root-1", "Not set")
    end

    test "attributes a folder to a registered root, never to an unset one" do
      mount_folder("/mnt/tank/media")
      mount_folder("/srv/elsewhere")
      {:ok, _roots} = Storage.put_mount_root("tank", "/mnt/tank")

      assert [
               %{source: "/mnt/tank/media", root: %{name: "tank"}},
               %{source: "/srv/elsewhere", root: nil}
             ] = Storage.binds(nil, Storage.mount_roots(), [])
    end

    test "the new volume dialog offers only roots that have a path", %{conn: conn} do
      {:ok, _roots} = Storage.put_mount_root("tank", "/mnt/tank")

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      view |> element("#new-volume") |> render_click()
      view |> form("#volume-form", volume: %{"backing" => "folder"}) |> render_change()

      roots = view |> element("#registered-roots") |> render() |> LazyHTML.from_fragment()
      assert LazyHTML.text(roots) == "/mnt/tank"
    end

    test "the new volume dialog has no roots line when no root has a path", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      view |> element("#new-volume") |> render_click()
      view |> form("#volume-form", volume: %{"backing" => "folder"}) |> render_change()

      assert has_element?(view, "#volume-device")
      refute has_element?(view, "#registered-roots")
    end
  end

  describe "Containers" do
    test "lists containers with folder mounts and says why none can be imported", %{conn: conn} do
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

      stub_daemon([
        container("aaa111", "sonarr", %{}),
        container("bbb222", "radarr", %{"homelab.managed" => "true"})
      ])

      {:ok, view, _html} = live(conn, ~p"/containers?tab=all")
      render(view)

      refute has_element?(view, "#containers-error")
      refute has_element?(view, "#containers-import")
      assert has_element?(view, "#containers-total", "2 containers")
      assert has_element?(view, "#containers-list", "sonarr")
      assert has_element?(view, "#containers-list", "radarr")
      assert has_element?(view, "#containers-list", "The adoption root is not set")
    end
  end
end
