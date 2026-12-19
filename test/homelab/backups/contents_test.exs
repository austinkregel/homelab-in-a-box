defmodule Homelab.Backups.ContentsTest do
  @moduledoc """
  Which of an app's mounts a backup holds, which it leaves out and says so, and which fail
  it.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.BackupDaemon
  alias Homelab.Backups
  alias Homelab.Backups.{Contents, Mount}
  alias Homelab.BackupTarget
  alias Homelab.Mocks.Orchestrator

  setup :verify_on_exit!

  setup do
    BackupTarget.configure_local()
    :ok
  end

  # An app whose container mounts `mounts`, as `{path, source, type}`.
  defp app(mounts, attrs \\ []) do
    mounts(mounts)
    insert(:deployment, Keyword.merge([external_id: "app"], attrs))
  end

  defp mounts(mounts) do
    mounts =
      for {path, source, type} <- mounts,
          do: %{target: path, source: source, type: type, read_only: false}

    stub(Orchestrator, :mounts, fn "app" -> {:ok, mounts} end)
  end

  defp plan(deployment), do: Contents.plan(deployment, fn _helper -> :ok end)

  defp paths(parts), do: Enum.map(parts, & &1.path)

  test "a volume and a folder on disk are backed up" do
    BackupDaemon.put_source("vol")
    BackupDaemon.put_source("/srv/app", filesystem: "xfs")
    deployment = app([{"/data", "vol", "volume"}, {"/config", "/srv/app", "bind"}])

    assert {:ok, %{parts: [data, config], skipped: []}} = plan(deployment)
    assert %{index: 0, path: "/data", kind: :dir, type: "volume", source: "vol"} = data
    assert %{index: 1, path: "/config", source: "/srv/app", filesystem: "xfs"} = config
    assert BackupDaemon.helpers() == []
  end

  for filesystem <- ~w(zfs overlay) do
    test "#{filesystem} is this host's disk, though the kernel lists it without a device" do
      BackupDaemon.put_source("/srv/app", filesystem: unquote(filesystem))
      assert {:ok, %{parts: [_one]}} = plan(app([{"/data", "/srv/app", "bind"}]))
    end
  end

  for filesystem <- ~w(cifs smb3 nfs nfs4) do
    test "a #{filesystem} share is left out, and the plan says why" do
      BackupDaemon.put_source("vol")
      BackupDaemon.put_source("/media", filesystem: unquote(filesystem))
      deployment = app([{"/data", "vol", "volume"}, {"/media", "/media", "bind"}])

      assert {:ok, %{parts: [%{path: "/data"}], skipped: [skip]}} = plan(deployment)
      assert %{path: "/media", source: "/media", reason: :network} = skip
    end
  end

  test "a share behind a volume is left out too" do
    BackupDaemon.put_source("vol")
    BackupDaemon.put_source("nas", filesystem: "nfs4")
    deployment = app([{"/data", "vol", "volume"}, {"/media", "nas", "volume"}])

    assert {:ok, %{parts: [%{path: "/data"}], skipped: [%{path: "/media", reason: :network}]}} =
             plan(deployment)
  end

  test "what is in memory, not files, or another app's is left out" do
    BackupDaemon.put_source("vol")
    BackupDaemon.put_source("/proc", filesystem: "proc")
    BackupDaemon.put_source("/var/run/docker.sock", filesystem: "tmpfs", kind: :other)
    BackupDaemon.put_source("/dev/thing", kind: :other)

    template =
      insert(:app_template,
        volumes: [
          %{"container_path" => "/data"},
          %{"container_path" => "/shared", "source" => "theirs", "borrowed" => true}
        ]
      )

    deployment =
      app(
        [
          {"/data", "vol", "volume"},
          {"/shared", "theirs", "volume"},
          {"/run", nil, "tmpfs"},
          {"/host/proc", "/proc", "bind"},
          {"/dev/thing", "/dev/thing", "bind"}
        ],
        app_template: template
      )

    assert {:ok, %{parts: [%{path: "/data"}], skipped: skipped}} = plan(deployment)

    assert Map.new(skipped, &{&1.path, &1.reason}) == %{
             "/shared" => :borrowed,
             "/run" => :memory,
             "/host/proc" => :memory,
             "/dev/thing" => :not_files
           }
  end

  test "a share inside a folder is left out and the folder is not" do
    BackupDaemon.put_source("/srv/app", inside: [{"a b/media", "cifs"}])

    assert {:ok, %{parts: [part], skipped: [skip]}} = plan(app([{"/app", "/srv/app", "bind"}]))
    assert %{path: "/app", inside: ["a b/media"]} = part
    assert %{path: "/app/a b/media", source: "/srv/app/a b/media", reason: :network} = skip
  end

  test "a disk inside a folder is a part of its own" do
    BackupDaemon.put_source("/srv/app", inside: [{"disk", "ext4"}])

    assert {:ok, %{parts: parts, skipped: []}} = plan(app([{"/app", "/srv/app", "bind"}]))

    assert [
             %{path: "/app", inside: ["disk"]},
             %{path: "/app/disk", type: "bind", source: "/srv/app/disk", inside: []}
           ] = parts
  end

  # The app sees its own mount there, and never what the host has under it.
  test "a filesystem hidden under another of the app's mounts is neither backed up nor listed" do
    BackupDaemon.put_source("/srv/app", inside: [{"media", "fuse.unknown"}])
    BackupDaemon.put_source("vol")
    deployment = app([{"/app", "/srv/app", "bind"}, {"/app/media", "vol", "volume"}])

    assert {:ok, %{parts: parts, skipped: []}} = plan(deployment)
    assert paths(parts) == ["/app", "/app/media"]
    assert hd(parts).inside == ["media"]
  end

  test "a filesystem HIAB does not know fails, naming it" do
    BackupDaemon.put_source("/pool", filesystem: "fuse.mergerfs")

    assert plan(app([{"/media", "/pool", "bind"}])) ==
             {:error, {:unknown_filesystem, "/media", "/pool", "fuse.mergerfs"}}
  end

  test "a filesystem mounted inside a volume fails" do
    BackupDaemon.put_source("vol", inside: [{"sub", "ext4"}])

    assert plan(app([{"/data", "vol", "volume"}])) ==
             {:error, {:mount_inside_volume, "vol", "sub"}}
  end

  for source <- ["/", "/var", "/var/lib/docker"] do
    test "a mount of #{source}, which holds Docker's data, is refused before it is mounted" do
      assert plan(app([{"/host", unquote(source), "bind"}])) ==
               {:error, {:mount_holds_docker, "/host", unquote(source)}}

      refute {:post, "/containers/create"} in BackupDaemon.calls()
    end
  end

  test "a volume that does not exist is never mounted, which would create it" do
    assert plan(app([{"/data", "gone", "volume"}])) == {:error, {:volume_missing, "gone"}}
    refute {:post, "/containers/create"} in BackupDaemon.calls()
  end

  test "a volume a Swarm service does not name is refused" do
    assert plan(app([{"/data", nil, "volume"}])) ==
             {:error, {:unsupported_mount, "/data", "unnamed volume"}}
  end

  test "an app with nothing of its own to back up says which it is" do
    BackupDaemon.put_source("/media", filesystem: "cifs")

    assert plan(app([])) == {:error, :no_mounts}

    assert plan(app([{"/media", "/media", "bind"}])) ==
             {:error, {:nothing_to_back_up, ["/media"]}}
  end

  # An unmounted share leaves the empty folder it mounts on. Backing that up would record
  # the app's library as empty, and a restore would make it so.
  test "a folder that was a share last time and is local now fails" do
    BackupDaemon.put_source("vol")
    BackupDaemon.put_source("/media", filesystem: "cifs")
    deployment = app([{"/data", "vol", "volume"}, {"/media", "/media", "bind"}])
    assert {:ok, _plan} = plan(deployment)

    BackupDaemon.put_source("/media")
    assert plan(deployment) == {:error, {:share_not_mounted, "/media", "/media"}}

    # Until it is back. Failing does not forget that it was a share.
    assert plan(deployment) == {:error, {:share_not_mounted, "/media", "/media"}}
    BackupDaemon.put_source("/media", filesystem: "cifs")
    assert {:ok, %{parts: [%{path: "/data"}]}} = plan(deployment)
  end

  test "the same path on another folder is not taken for the share" do
    BackupDaemon.put_source("vol")
    BackupDaemon.put_source("/media", filesystem: "cifs")
    deployment = app([{"/data", "vol", "volume"}, {"/media", "/media", "bind"}])
    assert {:ok, _plan} = plan(deployment)

    BackupDaemon.put_source("/srv/media")

    stub(Orchestrator, :mounts, fn "app" ->
      {:ok, [%{target: "/media", source: "/srv/media", type: "bind", read_only: false}]}
    end)

    assert {:ok, %{parts: [%{path: "/media"}]}} = plan(deployment)
  end

  describe "a mount the operator leaves out" do
    defp configured(volumes) do
      insert(:deployment,
        external_id: "app",
        app_template: build(:app_template, volumes: volumes)
      )
    end

    test "is in no backup, and is not looked at" do
      BackupDaemon.put_source("vol")
      BackupDaemon.put_source("/pool", filesystem: "fuse.mergerfs")

      deployment =
        configured([
          %{"container_path" => "/data", "source" => "vol"},
          %{"container_path" => "/media", "source" => "/pool/", "type" => "bind"}
        ])

      mounts([{"/data", "vol", "volume"}, {"/media", "/pool", "bind"}])
      assert {:error, {:unknown_filesystem, "/media", "/pool", _}} = plan(deployment)

      assert :ok = Backups.put_left_out(deployment, "/media", true)

      assert {:ok, %{parts: [%{path: "/data"}], skipped: [skip]}} = plan(deployment)
      assert %{path: "/media", source: "/pool", reason: :left_out} = skip

      assert :ok = Backups.put_left_out(deployment, "/media", false)
      assert {:error, {:unknown_filesystem, _, _, _}} = plan(deployment)
    end

    # Any of these fails the backup of the whole app.
    test "can be one no backup could hold" do
      BackupDaemon.put_source("vol")

      deployment =
        configured([
          %{"container_path" => "/data", "source" => "vol"},
          %{"container_path" => "/host", "source" => "/", "type" => "bind"}
        ])

      mounts([{"/data", "vol", "volume"}, {"/host", "/", "bind"}])
      assert {:error, {:mount_holds_docker, "/host", "/"}} = plan(deployment)

      assert :ok = Backups.put_left_out(deployment, "/host", true)
      assert {:ok, %{parts: [%{path: "/data"}]}} = plan(deployment)
    end

    test "is backed up again once something else is mounted there" do
      BackupDaemon.put_source("old")
      BackupDaemon.put_source("new")
      deployment = configured([%{"container_path" => "/data", "source" => "old"}])
      assert :ok = Backups.put_left_out(deployment, "/data", true)

      mounts([{"/data", "old", "volume"}])
      assert {:error, {:nothing_to_back_up, ["/data"]}} = plan(deployment)

      mounts([{"/data", "new", "volume"}])
      assert {:ok, %{parts: [%{path: "/data", source: "new"}]}} = plan(deployment)
      assert [%Mount{source: "new", left_out: false}] = Repo.all(Mount)
    end

    test "can be a disk inside a folder, and stays out while the folder is backed up" do
      BackupDaemon.put_source("/srv/app", inside: [{"disk", "ext4"}])

      deployment =
        configured([%{"container_path" => "/app", "source" => "/srv/app", "type" => "bind"}])

      mounts([{"/app", "/srv/app", "bind"}])
      assert {:ok, %{parts: [_app, _disk]}} = plan(deployment)
      assert :ok = Backups.put_left_out(deployment, "/app/disk", true)

      for _ <- 1..2 do
        assert {:ok, %{parts: [part], skipped: [skip]}} = plan(deployment)
        assert %{path: "/app", inside: ["disk"]} = part
        assert %{path: "/app/disk", reason: :left_out} = skip
      end

      # Nor is it missed while it is not mounted.
      BackupDaemon.put_source("/srv/app")
      assert {:ok, %{parts: [%{path: "/app"}]}} = plan(deployment)
    end

    test "is put back by a restore of a backup that holds it" do
      BackupDaemon.put_source("vol")
      deployment = configured([%{"container_path" => "/data", "source" => "vol"}])
      mounts([{"/data", "vol", "volume"}])
      assert :ok = Backups.put_left_out(deployment, "/data", true)

      assert {:ok, %{parts: [%{path: "/data"}]}} =
               Contents.plan(deployment, fn _ -> :ok end, ["/data"])

      assert {:error, {:nothing_to_back_up, _}} =
               Contents.plan(deployment, fn _ -> :ok end, ["/other"])

      assert [%Mount{left_out: true}] = Repo.all(Mount)
    end
  end

  describe "a question" do
    defp ask(source, deployment) do
      BackupDaemon.put_source(source, filesystem: "fuse.mergerfs")
      assert {:error, {:unknown_filesystem, _, _, _}} = plan(deployment)
    end

    defp folder(source) do
      deployment =
        insert(:deployment,
          external_id: "app",
          app_template:
            build(:app_template,
              volumes: [%{"container_path" => "/media", "source" => source, "type" => "bind"}]
            )
        )

      mounts([{"/media", source, "bind"}])
      deployment
    end

    test "about an unknown filesystem is answered for that filesystem and that folder" do
      deployment = folder("/pool")
      ask("/pool", deployment)
      assert :ok = Backups.confirm_mount(deployment, "/media")

      for _ <- 1..2, do: assert({:ok, %{parts: [%{path: "/media"}]}} = plan(deployment))

      BackupDaemon.put_source("/pool", filesystem: "fuse.sshfs")

      assert plan(deployment) ==
               {:error, {:unknown_filesystem, "/media", "/pool", "fuse.sshfs"}}

      assert :ok = Backups.confirm_mount(deployment, "/media")
      mounts([{"/media", "/other", "bind"}])
      BackupDaemon.put_source("/other", filesystem: "fuse.sshfs")
      assert {:error, {:unknown_filesystem, "/media", "/other", _}} = plan(deployment)
    end

    # What is under a pool that is not mounted is an empty folder of the host's own.
    test "is asked when a folder is on another filesystem than before" do
      deployment = folder("/pool")
      ask("/pool", deployment)
      assert :ok = Backups.confirm_mount(deployment, "/media")
      assert {:ok, _plan} = plan(deployment)

      BackupDaemon.put_source("/pool", filesystem: "ext4")
      changed = {:filesystem_changed, "/media", "/pool", "fuse.mergerfs", "ext4"}
      for _ <- 1..2, do: assert(plan(deployment) == {:error, changed})

      assert :ok = Backups.confirm_mount(deployment, "/media")
      assert {:ok, %{parts: [%{filesystem: "ext4"}]}} = plan(deployment)
    end

    test "about a folder that was a share is answered by saying it is this host's" do
      deployment = folder("/media")
      BackupDaemon.put_source("/media", filesystem: "cifs")
      assert {:error, {:nothing_to_back_up, _}} = plan(deployment)

      BackupDaemon.put_source("/media")
      assert plan(deployment) == {:error, {:share_not_mounted, "/media", "/media"}}

      assert :ok = Backups.confirm_mount(deployment, "/media")
      assert {:ok, %{parts: [%{path: "/media"}]}} = plan(deployment)

      # And is asked again if it is ever a share again.
      BackupDaemon.put_source("/media", filesystem: "cifs")
      assert {:error, {:nothing_to_back_up, _}} = plan(deployment)
      BackupDaemon.put_source("/media")
      assert {:error, {:share_not_mounted, _, _}} = plan(deployment)
    end

    # The folder is still there and still on disk, with the disk's files missing from it.
    test "is asked when a disk inside a folder is not mounted any more" do
      deployment = folder("/srv/app")
      BackupDaemon.put_source("/srv/app", inside: [{"photos", "ext4"}])
      assert {:ok, %{parts: [_folder, _photos]}} = plan(deployment)

      BackupDaemon.put_source("/srv/app")
      gone = {:error, {:nothing_mounted, "/media/photos", "/srv/app/photos"}}
      for _ <- 1..2, do: assert(plan(deployment) == gone)

      BackupDaemon.put_source("/srv/app", inside: [{"photos", "ext4"}])
      assert {:ok, %{parts: [_folder, _photos]}} = plan(deployment)

      BackupDaemon.put_source("/srv/app")
      assert plan(deployment) == gone
      assert :ok = Backups.confirm_mount(deployment, "/media/photos")
      assert {:ok, %{parts: [%{path: "/media", inside: []}]}} = plan(deployment)
    end

    test "goes away by itself once what was missing is back" do
      deployment = folder("/media")
      BackupDaemon.put_source("/media", filesystem: "cifs")
      plan(deployment)
      BackupDaemon.put_source("/media")
      plan(deployment)
      assert [%Mount{question: :changed, storage: :network, found: "ext4"}] = Repo.all(Mount)

      BackupDaemon.put_source("/media", filesystem: "cifs")
      plan(deployment)
      assert [%Mount{question: nil, storage: :network, found: nil}] = Repo.all(Mount)
      assert Backups.confirm_mount(deployment, "/media") == {:error, :no_question}
    end

    test "is recorded for every mount that has one, though the backup names the first" do
      BackupDaemon.put_source("/a", filesystem: "fuse.x")
      BackupDaemon.put_source("/b", filesystem: "fuse.y")

      assert {:error, {:unknown_filesystem, "/a", "/a", "fuse.x"}} =
               plan(app([{"/a", "/a", "bind"}, {"/b", "/b", "bind"}]))

      assert Mount |> Repo.all() |> Enum.map(&{&1.container_path, &1.question}) |> Enum.sort() ==
               [{"/a", :unknown_filesystem}, {"/b", :unknown_filesystem}]
    end

    # Docker's own directory can move to another disk without any app losing anything.
    test "is not asked about a volume whose filesystem changed" do
      BackupDaemon.put_source("vol")
      deployment = app([{"/data", "vol", "volume"}])
      assert {:ok, _plan} = plan(deployment)

      BackupDaemon.put_source("vol", filesystem: "xfs")
      assert {:ok, %{parts: [%{filesystem: "xfs"}]}} = plan(deployment)
    end
  end

  test "an orchestrator that cannot say what the app mounts fails the plan" do
    deployment = insert(:deployment, external_id: "app")
    stub(Orchestrator, :mounts, fn "app" -> {:error, :boom} end)

    assert plan(deployment) == {:error, {:mounts_unreadable, :boom}}
  end

  describe "mounts_alone/3" do
    test "covers each outermost mount inside a folder with a volume of the helper's own" do
      part = %{type: "bind", source: "/srv/app", inside: ["media", "media/sub", "media2"]}

      assert [folder | covers] = Contents.mounts_alone(part, "/hiab/0", read_only: true)

      assert %{
               "Source" => "/srv/app",
               "ReadOnly" => true,
               "BindOptions" => %{"NonRecursive" => true}
             } =
               folder

      assert Enum.map(covers, & &1["Target"]) == ["/hiab/0/media", "/hiab/0/media2"]
      assert Enum.all?(covers, &(&1["Type"] == "volume" and not is_map_key(&1, "Source")))
    end
  end

  test "reading fails when the tar does not have every file" do
    dir = BackupDaemon.put_source("vol")
    File.write!(Path.join(dir, "a"), "one")
    {:ok, plan} = plan(app([{"/data", "vol", "volume"}]))
    {:ok, %{source: source, entries: %{0 => 2}}} = Contents.open(plan, fn _ -> :ok end)

    count = fn chunk, bytes -> {:cont, bytes + byte_size(chunk)} end
    assert {:ok, bytes} = source.(0, count)
    assert bytes > 0

    File.write!(Path.join(dir, "b"), "written while it was read")
    assert source.(0, count) == {:error, {:files_missed, "/data", 2, 3}}
  end
end
