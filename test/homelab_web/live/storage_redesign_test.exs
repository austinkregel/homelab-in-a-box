defmodule HomelabWeb.StorageRedesignTest do
  @moduledoc """
  The Storage page on the design system: its header and stat tiles, the segmented view
  switch, the disk, volume, root and folder tables with their empty, loading and error
  states, and the dialogs for creating, mounting, registering and deleting. Every render
  is checked for daisyUI classes.
  """
  use HomelabWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest
  import Homelab.Factory

  alias Homelab.Storage
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global

  setup do
    Homelab.Settings.evict("storage_mount_roots")
    on_exit(fn -> Homelab.Settings.delete("storage_mount_roots") end)
    :ok
  end

  defp stub_volumes(volumes) do
    stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, volumes} end)
    :ok
  end

  defp volume(name, labels \\ %{}), do: %{name: name, driver: "local", labels: labels}

  # Renders the view and asserts the HTML carries no daisyUI class.
  defp clean!(view) do
    html = render(view)
    assert DaisyClasses.find(html) == []
    html
  end

  defp mounting(template_name, source, opts) do
    tenant = Keyword.get_lazy(opts, :tenant, fn -> insert(:tenant) end)

    template =
      insert(:app_template,
        slug: String.downcase(template_name),
        name: template_name,
        volumes: []
      )

    insert(:deployment,
      tenant: tenant,
      app_template: template,
      volumes_override: [
        %{
          "container_path" => Keyword.get(opts, :path, "/data"),
          "type" => Keyword.get(opts, :type, "volume"),
          "source" => source,
          "borrowed" => Keyword.get(opts, :borrowed, false)
        }
      ]
    )
  end

  describe "the frame" do
    test "opens with its header, stat tiles and the view switch", %{conn: conn} do
      stub_volumes([volume("one"), volume("two")])

      {:ok, view, _html} = live(conn, ~p"/storage")
      clean!(view)

      assert has_element?(view, "#storage-header h1", "Storage")
      assert has_element?(view, "#storage-header #storage-refresh")

      for id <- ~w(stat-disks stat-volumes stat-mounts stat-reclaimable) do
        assert has_element?(view, "#storage-stats ##{id}.hl-stat")
      end

      assert has_element?(view, "#stat-volumes strong", "2")

      assert has_element?(view, "#storage-tabs[role='tablist']")
      assert has_element?(view, "#storage-tab-disks[aria-selected='true']")
      assert has_element?(view, "#storage-tab-volumes[aria-selected='false']", "2")
      assert has_element?(view, "#storage-tab-mounts[aria-selected='false']")
    end

    test "the view switch patches to the chosen view", %{conn: conn} do
      stub_volumes([])

      {:ok, view, _html} = live(conn, ~p"/storage")

      view |> element("#storage-tab-volumes") |> render_click()

      assert_patch(view, ~p"/storage?tab=volumes")
      assert has_element?(view, "#storage-tab-volumes[aria-selected='true']")
      assert has_element?(view, "#storage-volumes")
      assert has_element?(view, "#new-volume")
      refute has_element?(view, "#add-mount")
      clean!(view)

      view |> element("#storage-tab-mounts") |> render_click()

      assert_patch(view, ~p"/storage?tab=mounts")
      assert has_element?(view, "#storage-mounts")
      assert has_element?(view, "#add-mount")
      refute has_element?(view, "#new-volume")
      clean!(view)
    end

    # Refresh hands the size lookup to the next message, so the render that answers the
    # click is the one taken while sizes are being asked for.
    test "shows the sizing state while volume sizes load, then clears it", %{conn: conn} do
      stub_volumes([volume("cache")])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")

      html = view |> element("#storage-refresh") |> render_click()
      assert DaisyClasses.find(html) == []

      doc = LazyHTML.from_fragment(html)
      assert LazyHTML.query(doc, "#storage-refresh-spinner") |> Enum.count() == 1
      assert LazyHTML.query(doc, "#volumes-sizing") |> Enum.count() == 1
      assert LazyHTML.query(doc, "#stat-volumes .hl-subtle") |> LazyHTML.text() == "sizing…"

      _ = :sys.get_state(view.pid)
      clean!(view)

      refute has_element?(view, "#storage-refresh-spinner")
      refute has_element?(view, "#volumes-sizing")
    end
  end

  describe "disks" do
    test "lists every filesystem df reports, or says there are none", %{conn: conn} do
      stub_volumes([])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=disks")
      clean!(view)

      case Storage.host_disks() do
        [] ->
          assert has_element?(view, "#disks-empty")
          refute has_element?(view, "#disks-table")

        disks ->
          refute has_element?(view, "#disks-empty")

          for {disk, index} <- Enum.with_index(disks) do
            assert has_element?(view, "#disk-#{index}", disk.mount)
            assert has_element?(view, "#disk-#{index} [role='meter']")
          end
      end
    end
  end

  describe "volumes" do
    test "a volume's row names who mounts it, its tags, size and driver", %{conn: conn} do
      tenant = insert(:tenant)
      plex = mounting("Plex", "music-library", tenant: tenant, path: "/music")

      _sonarr =
        mounting("Sonarr", "music-library", tenant: tenant, path: "/music", borrowed: true)

      stub_volumes([volume("music-library", %{"homelab.adopted" => "true"})])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      clean!(view)

      row = "#volumes-table #volume-music-library"
      assert has_element?(view, row, "music-library")
      assert has_element?(view, "#{row} .hl-tag", "Adopted")
      assert has_element?(view, "#{row} .hl-tag", "Shared by 2 apps")
      assert has_element?(view, "#{row} a[href='/deployments/#{plex.id}']", "Plex")
      assert has_element?(view, row, "borrowed")
      assert has_element?(view, row, "local")
      refute has_element?(view, "#{row} .hl-state", "Unreferenced")
    end

    # Mount and Delete are two buttons on one line: the cell's row does not wrap, and
    # neither does a button's label.
    test "a row's actions sit side by side on one line", %{conn: conn} do
      stub_volumes([volume("cache")])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      clean!(view)

      actions = "#volume-cache .hl-row.flex-nowrap"
      assert has_element?(view, "#{actions} #volume-cache-mount.hl-btn")
      assert has_element?(view, "#{actions} #volume-cache-delete.hl-btn")
    end

    test "an unmounted volume says so", %{conn: conn} do
      stub_volumes([volume("leftovers")])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      clean!(view)

      assert has_element?(view, "#volume-leftovers", "No deployment mounts this.")
      refute has_element?(view, "#volume-leftovers .hl-tag", "Shared by")
    end

    test "no volumes is an empty state, not an empty table", %{conn: conn} do
      stub_volumes([])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      clean!(view)

      assert has_element?(view, "#volumes-empty")
      refute has_element?(view, "#volumes-table")
      refute has_element?(view, "#volumes-error")
    end

    test "a listing failure is an error notice with the reason behind Details",
         %{conn: conn} do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:error, :econnrefused} end)

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      clean!(view)

      assert has_element?(view, "#volumes-error[role='alert']", "Could not list volumes")
      assert has_element?(view, "#volumes-error details code", ":econnrefused")
      refute has_element?(view, "#volumes-table")
      refute has_element?(view, "#volumes-empty")
      assert has_element?(view, "#stat-volumes strong", "—")
    end
  end

  describe "deleting a volume" do
    test "the dialog lists the deployments that still mount it", %{conn: conn} do
      mounting("Plex", "plex-config", path: "/config")
      stub_volumes([volume("plex-config")])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      view |> element("#volume-plex-config-delete") |> render_click()
      clean!(view)

      assert has_element?(view, "#delete-volume-dialog [role='dialog']")
      assert has_element?(view, "#delete-volume-dialog-title", "Delete plex-config?")

      assert has_element?(
               view,
               "#delete-volume-consumers",
               "1 deployment still mounts it"
             )

      assert has_element?(view, "#delete-volume-consumer-list li", "Plex")
      refute has_element?(view, "#delete-volume-unclaimed")
    end

    test "an unclaimed volume points at Containers instead", %{conn: conn} do
      stub_volumes([volume("stray")])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      view |> element("#volume-stray-delete") |> render_click()
      clean!(view)

      assert has_element?(view, "#delete-volume-unclaimed a[href='/containers']")
      refute has_element?(view, "#delete-volume-consumers")
    end

    test "Keep it closes the dialog without deleting", %{conn: conn} do
      stub_volumes([volume("stray")])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      view |> element("#volume-stray-delete") |> render_click()
      view |> element("#delete-volume-cancel") |> render_click()
      clean!(view)

      refute has_element?(view, "#delete-volume-dialog")
      assert has_element?(view, "#volume-stray")
    end

    test "a refused delete closes the dialog and says why", %{conn: conn} do
      stub_volumes([volume("stray")])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      view |> element("#volume-stray-delete") |> render_click()
      view |> element("#delete-volume-confirm") |> render_click()
      clean!(view)

      refute has_element?(view, "#delete-volume-dialog")
      assert has_element?(view, "#flash-error", "Docker refused the delete")
    end
  end

  describe "the new volume dialog" do
    test "opens, reveals the folder field for a folder-backed volume, and closes on Escape",
         %{conn: conn} do
      stub_volumes([])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      view |> element("#new-volume") |> render_click()
      clean!(view)

      assert has_element?(view, "#volume-dialog #volume-form")
      assert has_element?(view, "#volume-submit[type='submit'][form='volume-form']")
      assert has_element?(view, "#volume-backing-docker input[checked]")
      refute has_element?(view, "#volume-device")

      view |> form("#volume-form", volume: %{"backing" => "folder"}) |> render_change()
      clean!(view)

      assert has_element?(view, "#volume-backing-folder input[checked]")
      assert has_element?(view, "#volume-device")

      view |> element("#volume-dialog") |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, "#volume-dialog")
    end

    test "a refused name shows the reason in the dialog", %{conn: conn} do
      stub_volumes([])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      view |> element("#new-volume") |> render_click()

      view
      |> form("#volume-form", volume: %{"name" => "not a valid name!"})
      |> render_submit()

      clean!(view)
      assert has_element?(view, "#volume-dialog #volume-form-error")
    end
  end

  describe "the mount dialog" do
    test "the kind decides between a host path and the volume picker", %{conn: conn} do
      stub_volumes([volume("music-library")])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=mounts")
      view |> element("#add-mount") |> render_click()
      clean!(view)

      assert has_element?(view, "#mount-dialog #mount-form")
      assert has_element?(view, "#mount-deployment option[value='']", "Choose a deployment…")
      assert has_element?(view, "#mount-source-path")
      refute has_element?(view, "#mount-source-choice")

      view |> form("#mount-form", mount: %{"type" => "volume"}) |> render_change()
      clean!(view)

      refute has_element?(view, "#mount-source-path")
      assert has_element?(view, "#mount-source-choice optgroup option[value='music-library']")
      refute has_element?(view, "#mount-source-name")

      view
      |> form("#mount-form", mount: %{"type" => "volume", "source_choice" => "__custom__"})
      |> render_change()

      clean!(view)
      assert has_element?(view, "#mount-source-name")
    end

    test "opened from a volume's row, it starts on that volume", %{conn: conn} do
      stub_volumes([volume("music-library"), volume("media-cache")])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")
      view |> element("#volume-music-library-mount") |> render_click()
      clean!(view)

      assert has_element?(view, "#mount-type option[value='volume'][selected]")
      assert has_element?(view, "#mount-source-choice option[value='music-library'][selected]")
      assert has_element?(view, "#mount-source-choice option[value='media-cache']")
    end

    test "a missing deployment shows the reason in the dialog", %{conn: conn} do
      stub_volumes([])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=mounts")
      view |> element("#add-mount") |> render_click()

      view
      |> form("#mount-form",
        mount: %{"type" => "bind", "source" => "/mnt/tank", "container_path" => "/media"}
      )
      |> render_submit()

      clean!(view)
      assert has_element?(view, "#mount-dialog #mount-form-error", "pick a deployment")
    end
  end

  describe "mount roots" do
    test "lists the built-ins with a tag and a registered root with Forget", %{conn: conn} do
      stub_volumes([])
      {:ok, _roots} = Storage.put_mount_root("tank", "/mnt/tank")

      {:ok, view, _html} = live(conn, ~p"/storage?tab=mounts")
      clean!(view)

      assert has_element?(view, "#mount-root-0", "Adoption root")
      assert has_element?(view, "#mount-root-0 .hl-tag", "Built-in")
      refute has_element?(view, "#mount-root-0 button")
      assert has_element?(view, "#mount-root-1", "Managed root")
      assert has_element?(view, "#mount-root-1 .hl-tag", "Built-in")

      assert has_element?(view, "#mount-root-2", "/mnt/tank")
      refute has_element?(view, "#mount-root-2 .hl-tag")

      view
      |> element("#mount-root-2 button[phx-click='delete_root']", "Forget")
      |> render_click()

      clean!(view)
      refute has_element?(view, "#mount-root-2")
      assert Storage.custom_roots() == []
    end

    test "Register opens the root dialog and saves the root", %{conn: conn} do
      stub_volumes([])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=mounts")
      view |> element("#register-root") |> render_click()
      clean!(view)

      assert has_element?(view, "#root-dialog #root-form")

      view
      |> form("#root-form", root: %{"name" => "tank", "path" => "/mnt/tank"})
      |> render_submit()

      clean!(view)
      refute has_element?(view, "#root-dialog")
      assert has_element?(view, "#mount-root-2", "tank")
    end
  end

  describe "host folders" do
    test "no folder mounts is an empty state", %{conn: conn} do
      stub_volumes([])

      {:ok, view, _html} = live(conn, ~p"/storage?tab=mounts")
      clean!(view)

      assert has_element?(view, "#binds-empty")
      refute has_element?(view, "#binds-table")
    end

    test "a folder's row names its root, who mounts it, and the disk under it",
         %{conn: conn} do
      stub_volumes([])
      {:ok, _roots} = Storage.put_mount_root("tank", "/mnt/tank")
      tenant = insert(:tenant)
      plex = mounting("Plex", "/mnt/tank/media", tenant: tenant, type: "bind", path: "/media")
      mounting("Radarr", "/mnt/tank/media", tenant: tenant, type: "bind", path: "/movies")

      {:ok, view, _html} = live(conn, ~p"/storage?tab=mounts")
      clean!(view)

      assert has_element?(view, "#binds-table #bind-0", "/mnt/tank/media")
      assert has_element?(view, "#bind-0 .hl-tag", "Under tank")
      assert has_element?(view, "#bind-0 .hl-tag", "Shared by 2 apps")
      assert has_element?(view, "#bind-0 a[href='/deployments/#{plex.id}']", "Plex")
      assert has_element?(view, "#bind-0", "Radarr")

      [bind] = Storage.binds()

      if bind.disk do
        assert has_element?(view, "#bind-0", bind.disk.mount)
      else
        assert has_element?(view, "#bind-0 .hl-state", "Not on any filesystem")
      end
    end
  end
end
