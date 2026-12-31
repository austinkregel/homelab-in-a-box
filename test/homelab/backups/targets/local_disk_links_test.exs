defmodule Homelab.Backups.Targets.LocalDiskLinksTest do
  @moduledoc """
  A backup folder that somebody else can write to, who puts links and pipes in it. HIAB
  changes nothing outside the folder, reads nothing from outside it, and waits for nothing.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Inventory, Keys, ReadError, StoredManifest}
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.BackupTarget

  @moduletag :capture_log

  setup do
    target = BackupTarget.configure_local()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
    app = insert(:deployment, app_template: insert(:app_template, slug: "vault"))
    BackupTarget.seed_service!("vault", %{"a.txt" => "vault"})

    outside = Path.join(target.base, "outside")
    File.mkdir_p!(outside)
    victim = Path.join(outside, "00000000")
    File.write!(victim, "not HIAB's")

    Map.merge(target, %{
      app: app,
      outside: outside,
      victim: victim,
      config: %{root: target.backup_root}
    })
  end

  defp back_up!(app) do
    job = insert(:backup_job, deployment: app, status: :pending)
    {:ok, %{status: :completed} = job} = Backups.execute_backup(job)
    job
  end

  defp write(config, key, frame) do
    with {:ok, handle} <- LocalDisk.open(config, key),
         {:ok, handle} <- LocalDisk.write(handle, frame),
         do: LocalDisk.close(handle)
  end

  defp read(config, key) do
    with {:ok, frames} <- LocalDisk.read_stream(config, key, frame_size: 1000),
         do: {:ok, Enum.join(frames)}
  end

  defp pipe!(path) do
    File.mkdir_p!(Path.dirname(path))
    {_, 0} = System.cmd("mkfifo", [path])
  end

  # Gives up on one that waits for a pipe, which a test would otherwise do for ever.
  defp within_seconds(fun) do
    task = Task.async(fun)
    Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill) || :waits
  end

  describe "a link where HIAB is about to write a manifest" do
    for file <- ~w(secret_key_base recovery_key) do
      test "is not written through, over #{file}", ctx do
        job = back_up!(ctx.app)
        file = Path.join(ctx.secrets, unquote(file))
        unless File.exists?(file), do: File.write!(file, "the key that opens the passwords")
        before = File.read!(file)

        manifest = Path.join(ctx.backup_root, StoredManifest.key(job.archive_key))
        File.rm_rf!(manifest)
        File.mkdir_p!(manifest <> ".partial/frames")
        File.ln_s!(file, manifest <> ".partial/frames/00000000")

        assert {:ok, _} = Inventory.look()

        assert File.read!(file) == before
        assert {:ok, _key} = Keys.current()
        assert Repo.get(BackupJob, job.id).archive_state == :present
        assert File.lstat!(Path.join(manifest, "frames/00000000")).type == :regular
      end
    end
  end

  describe "writing" do
    test "starts over in the place of whatever was there", ctx do
      partial = Path.join(ctx.backup_root, "vault/1.partial")
      File.mkdir_p!(Path.dirname(partial))

      for link <- ["", "/frames", "/frames/00000000"] do
        File.mkdir_p!(Path.dirname(partial <> link))
        File.ln_s!(if(link =~ "0000", do: ctx.victim, else: ctx.outside), partial <> link)

        assert {:ok, %{bytes: 7}} = write(ctx.config, "vault/1", "archive")
        assert read(ctx.config, "vault/1") == {:ok, "archive"}
        assert File.ls!(ctx.outside) == ["00000000"]
        assert File.read!(ctx.victim) == "not HIAB's"
      end
    end

    test "stops when a link takes the place of what it made", ctx do
      {:ok, handle} = LocalDisk.open(ctx.config, "vault/1")
      frames = Path.join(ctx.backup_root, "vault/1.partial/frames")
      File.rmdir!(frames)
      File.ln_s!(ctx.outside, frames)

      assert {:error, {:write_failed, _, :enotdir}} = LocalDisk.write(handle, "archive")
      assert LocalDisk.abort(handle) == :ok
      assert File.read!(ctx.victim) == "not HIAB's"

      {:ok, handle} = LocalDisk.open(ctx.config, "vault/1")
      File.ln_s!(ctx.victim, Path.join(frames, "00000000"))
      assert {:error, {:write_failed, _, :eexist}} = LocalDisk.write(handle, "archive")
      assert File.read!(ctx.victim) == "not HIAB's"
    end

    test "does not go into a folder that is a link", ctx do
      File.ln_s!(ctx.outside, Path.join(ctx.backup_root, "vault"))
      assert write(ctx.config, "vault/1", "archive") == {:error, :enotdir}
      assert File.ls!(ctx.outside) == ["00000000"]
    end

    test "does not put the mark in another file", ctx do
      mark = Path.join(ctx.backup_root, "HOMELAB-BACKUPS.txt")
      File.rm!(mark)
      File.ln_s!(ctx.victim, mark)

      refute LocalDisk.marked?(ctx.config)
      assert LocalDisk.mark(ctx.config) == {:error, :eexist}
      assert File.read!(ctx.victim) == "not HIAB's"
    end
  end

  test "deleting takes away a link, and not what it leads to", ctx do
    File.mkdir_p!(Path.join(ctx.outside, "1/frames"))
    File.write!(Path.join(ctx.outside, "1/frames/00000000"), "somebody's")
    File.mkdir_p!(Path.join(ctx.backup_root, "vault"))

    File.ln_s!(Path.join(ctx.outside, "1"), Path.join(ctx.backup_root, "vault/1"))
    File.ln_s!(ctx.outside, Path.join(ctx.backup_root, "other"))

    assert LocalDisk.delete(ctx.config, "vault/1") == :ok
    assert LocalDisk.delete(ctx.config, "other/1") == {:error, :enotdir}
    assert LocalDisk.discard(ctx.config, "other/1") == {:error, :enotdir}
    assert File.ls!(Path.join(ctx.backup_root, "vault")) == []
    assert File.read!(Path.join(ctx.outside, "1/frames/00000000")) == "somebody's"
  end

  describe "looking" do
    test "finds no archive behind a link", ctx do
      write(ctx.config, "vault/1", "archive")
      write(%{root: ctx.outside}, "vault/2", "archive")
      File.ln_s!(Path.join(ctx.outside, "vault"), Path.join(ctx.backup_root, "linked"))

      File.ln_s!(
        Path.join(ctx.outside, "vault/2"),
        Path.join(ctx.backup_root, "vault/2")
      )

      File.mkdir_p!(Path.join(ctx.backup_root, "vault/3"))

      File.ln_s!(
        Path.join(ctx.outside, "vault/2/frames"),
        Path.join(ctx.backup_root, "vault/3/frames")
      )

      assert {:ok, [%{key: "vault/1", bytes: 7}]} = LocalDisk.list(ctx.config, "")
      assert LocalDisk.list(ctx.config, "linked") == {:ok, []}

      for key <- ~w(linked/2 vault/2 vault/3) do
        assert {:error, {:not_found, ^key, :enotdir}} = LocalDisk.stat(ctx.config, key)
        assert {:error, {:not_found, ^key, :enotdir}} = read(ctx.config, key)
      end
    end

    test "ends when links lead back to the folder", ctx do
      File.ln_s!(".", Path.join(ctx.backup_root, "a"))
      File.ln_s!(".", Path.join(ctx.backup_root, "b"))
      assert within_seconds(fn -> LocalDisk.list(ctx.config, "") end) == {:ok, {:ok, []}}
    end

    test "counts only files, and reads nothing else", ctx do
      write(ctx.config, "vault/1", "archive")
      frames = Path.join(ctx.backup_root, "vault/1/frames")
      File.ln_s!(ctx.victim, Path.join(frames, "00000001"))
      assert {:ok, %{bytes: 7, frames: 1}} = LocalDisk.stat(ctx.config, "vault/1")

      assert_raise ReadError, fn -> read(ctx.config, "vault/1") end
      File.rm!(Path.join(frames, "00000001"))
      pipe!(Path.join(frames, "00000001"))

      assert {:ok, :refused} =
               within_seconds(fn ->
                 try do
                   read(ctx.config, "vault/1")
                 rescue
                   ReadError -> :refused
                 end
               end)
    end

    test "does not wait for a pipe where a manifest should be", ctx do
      job = back_up!(ctx.app)
      key = "vault/20991231T000000Z-9-ffffffff"
      File.mkdir_p!(Path.join([ctx.backup_root, key, "frames"]))
      pipe!(Path.join([ctx.backup_root, StoredManifest.key(key), "frames", "00000000"]))
      File.rm_rf!(Path.join(ctx.backup_root, job.archive_key))

      assert {:ok, {:ok, [%{key: ^key, state: :unreadable}]}} = within_seconds(&Inventory.look/0)
      assert Repo.get(BackupJob, job.id).archive_state == :missing
    end
  end

  test "the folder itself can be a link", ctx do
    real = Path.join(ctx.base, "disk")
    link = Path.join(ctx.base, "backups-link")
    File.mkdir_p!(real)
    File.ln_s!(real, link)
    config = %{root: link}

    assert LocalDisk.mark(config) == :ok
    assert LocalDisk.marked?(config)
    assert {:ok, _} = write(config, "vault/1", "archive")
    assert read(config, "vault/1") == {:ok, "archive"}
    assert {:ok, [%{key: "vault/1"}]} = LocalDisk.list(config, "")
    assert LocalDisk.delete(config, "vault/1") == :ok
    assert File.ls!(Path.join(real, "vault")) == []
  end
end
