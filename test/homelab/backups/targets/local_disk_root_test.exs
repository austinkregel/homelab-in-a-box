defmodule Homelab.Backups.Targets.LocalDiskRootTest do
  @moduledoc """
  A folder nothing is mounted at is part of HIAB's own container, and is deleted with it.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Phoenix.LiveViewTest

  alias Homelab.Backups
  alias Homelab.Backups.{Failure, TargetConfig}
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.BackupTarget

  # A container's own table: its root, what Docker adds, a folder of the host's, one with a
  # space in its name, and a tmpfs mounted inside the first.
  @mountinfo """
  2897 2711 0:279 / / rw,relatime - overlay overlay rw,lowerdir=/l,upperdir=/u,workdir=/w
  2900 2897 0:434 / /dev rw,nosuid - tmpfs tmpfs rw,size=65536k,mode=755,inode64
  2907 2897 8:2 /containers/ed0f/hosts /etc/hosts rw,relatime - ext4 /dev/sda2 rw
  2910 2897 8:2 /srv/homelab /srv/homelab rw,relatime master:1 shared:7 - ext4 /dev/sda2 rw
  2911 2897 8:2 /my\\040disk /my\\040disk rw,relatime - cifs //nas/disk rw
  2912 2910 0:99 / /srv/homelab/scratch rw,relatime - tmpfs tmpfs rw
  """

  describe "kept?/2" do
    test "is whether something that outlives the container is mounted there" do
      for {path, kept?} <- [
            {"/srv/homelab", true},
            {"/srv/homelab/backups/not/made/yet", true},
            {"/my disk/backups", true},
            {"/srv/homelab/scratch/backups", false},
            {"/srv/homelab/../elsewhere", false},
            {"/srv/homelab-backups", false},
            {"/srv", false},
            {"/backups", false},
            {"/", false},
            {"/dev/shm", false}
          ] do
        assert LocalDisk.kept?(path, @mountinfo) == kept?, path
      end
    end
  end

  describe "a destination folder that is not mounted into HIAB's container" do
    setup do
      BackupTarget.configure_local()
      keys = TargetConfig.settings_keys()
      Homelab.Settings.set(keys.root, "/not-mounted/backups", category: "backups")

      previous = Application.fetch_env(:homelab, :containerized)
      Application.put_env(:homelab, :containerized, true)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:homelab, :containerized, value)
          :error -> Application.delete_env(:homelab, :containerized)
        end
      end)
    end

    # No orchestrator call is stubbed, so stopping the app would fail the test.
    test "fails the backup before the app is stopped, and makes no folder" do
      job = insert(:backup_job)

      assert {:ok, job} = Backups.execute_backup(job)

      assert job.status == :failed
      described = Failure.from_message(job.error_message)
      assert described.summary =~ "/not-mounted/backups"
      assert described.fix =~ "Mount"
      refute File.exists?("/not-mounted")
    end

    test "can still be read from, for what is already there" do
      assert {:ok, LocalDisk, %{root: "/not-mounted/backups"}} = TargetConfig.resolve()

      assert TargetConfig.resolve_for_writing() ==
               {:error, {:backup_root_not_mounted, "/not-mounted/backups"}}
    end

    test "is said in Settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=backups")
      assert has_element?(view, "#backup-target-status.hl-ink-error", "Not mounted")

      view
      |> form("#settings-form", %{"target" => %{"root" => "/also/not-mounted"}})
      |> render_submit()

      assert has_element?(view, "#flash-error", "/also/not-mounted")
    end
  end

  test "any folder will do when HIAB does not run in a container" do
    BackupTarget.configure_local()
    Application.put_env(:homelab, :containerized, false)
    on_exit(fn -> Application.delete_env(:homelab, :containerized) end)

    assert {:ok, LocalDisk, _config} = TargetConfig.resolve_for_writing()
  end
end
