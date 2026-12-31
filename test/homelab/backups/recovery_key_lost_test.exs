defmodule Homelab.Backups.RecoveryKeyLostTest do
  @moduledoc """
  A recovery key that is gone, damaged or another one than was confirmed. HIAB never makes
  itself a new one then: it would go on writing backups that the key the operator stored
  does not open.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Failure, Instance, Keys}
  alias Homelab.Backups.Instance.{Backup, Schedule}
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.Notifications.Notification
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    target = BackupTarget.configure_local()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})

    on_exit(fn ->
      for key <- ~w(backup_recovery_key_escrowed backup_recovery_key_asked_again),
          do: Settings.evict(key)
    end)

    template = insert(:app_template, slug: "photos", name: "Photos")
    deployment = insert(:deployment, app_template: template)
    BackupTarget.seed_service!("photos", %{"a.txt" => "data"})

    Map.put(target, :deployment, deployment)
  end

  defp back_up_app!(deployment) do
    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
    {job.status, job.error_message}
  end

  defp stored(root), do: root |> Path.join("*/*") |> Path.wildcard()

  defp another_key! do
    File.rm!(Keys.key_path())
    Keys.ensure!()
  end

  describe "an app's backup" do
    test "makes the key when there never was one", ctx do
      File.rm!(Keys.key_path())

      assert {:completed, nil} = back_up_app!(ctx.deployment)
      assert Keys.provisioned?()
      refute Keys.escrowed?()
    end

    test "fails once a confirmed key is gone, and makes no other", ctx do
      :ok = Keys.mark_escrowed()
      File.rm!(Keys.key_path())

      assert {:failed, message} = back_up_app!(ctx.deployment)
      assert message =~ "The recovery key is not on this machine any more"
      refute Keys.provisioned?()
      assert stored(ctx.backup_root) == []
    end

    test "fails once the key of an earlier backup is gone, confirmed or not", ctx do
      assert {:completed, nil} = back_up_app!(ctx.deployment)
      File.rm!(Keys.key_path())

      assert {:failed, message} = back_up_app!(ctx.deployment)
      assert message =~ "The recovery key is not on this machine any more"
      refute Keys.provisioned?()
      assert [_the_first, _its_manifest] = stored(ctx.backup_root)
    end

    test "fails on a key file that is damaged, which it leaves alone", ctx do
      File.write!(Keys.key_path(), "half a k")

      assert {:failed, message} = back_up_app!(ctx.deployment)
      assert message =~ "HIAB cannot read a key from it"
      assert File.read!(Keys.key_path()) == "half a k"
    end

    test "cannot be read back without its key, and says so", ctx do
      {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: ctx.deployment))
      File.rm!(Keys.key_path())

      assert Backups.verify_backup(job) == {:error, :recovery_key_missing}
      refute Keys.provisioned?()
    end
  end

  describe "the confirmation" do
    test "is of the key that was there, not of one that took its place" do
      :ok = Keys.mark_escrowed()
      assert Keys.escrowed?()

      another_key!()
      refute Keys.escrowed?()
      assert Instance.ready() == {:error, :recovery_key_not_stored}

      :ok = Keys.mark_escrowed()
      assert Keys.escrowed?()
    end

    test "ends with the key, and with a file that cannot be read" do
      :ok = Keys.mark_escrowed()

      File.write!(Keys.key_path(), "half a k")
      refute Keys.escrowed?()
      assert Instance.ready() == {:error, {:recovery_key_unreadable, :malformed}}

      File.rm!(Keys.key_path())
      File.mkdir!(Keys.key_path())
      assert Instance.ready() == {:error, {:recovery_key_unreadable, :eisdir}}

      File.rmdir!(Keys.key_path())
      refute Keys.escrowed?()
      assert Instance.ready() == {:error, :recovery_key_missing}
    end

    test "comes back with the key" do
      :ok = Keys.mark_escrowed()
      kept = File.read!(Keys.key_path())
      another_key!()

      File.write!(Keys.key_path(), kept)
      assert Keys.escrowed?()
    end
  end

  # HIAB recorded a confirmation without the key it was of, and made a new key when the file
  # of the old one was missing.
  describe "a confirmation from before HIAB recorded which key it was of" do
    setup do
      {:ok, _} = Settings.set("backup_recovery_key_escrowed", "true", category: "backups")
      :ok
    end

    test "is not of the key that is there, and has to be given again" do
      refute Keys.escrowed?()
      assert Instance.ready() == {:error, :recovery_key_confirm_again}
      assert Instance.request_backup() == {:error, :recovery_key_confirm_again}

      :ok = Keys.mark_escrowed()
      assert Instance.ready() == :ok
    end

    test "leaves the backups of apps as they were", ctx do
      assert {:completed, nil} = back_up_app!(ctx.deployment)
      assert {:error, :recovery_key_confirm_again} = Instance.ready()
    end

    # Nobody has asked for backups of HIAB yet, so one that fails would tell them nothing.
    test "starts no backup of HIAB, until it is given again" do
      now = ~U[2026-12-18 04:00:00Z]
      for _ <- 1..2, do: assert(Instance.take_due_slot(now) == nil)
      assert Instance.next_run_at(Instance.schedule(), now) == nil
      assert Repo.all(Backup) == []

      :ok = Keys.mark_escrowed()
      assert Instance.take_due_slot(now) == nil
      assert %Backup{trigger: :scheduled} = Instance.take_due_slot(DateTime.add(now, 1, :day))
    end

    test "is asked for by one notification to each administrator, once" do
      admins = for _ <- 1..2, do: insert(:user, role: :admin).id
      insert(:user, role: :member)

      for _ <- 1..2, do: :ok = Instance.ask_to_confirm_again()

      sent = Repo.all(Notification)
      assert Enum.sort(Enum.map(sent, & &1.user_id)) == Enum.sort(admins)

      for notification <- sent do
        assert notification.title == "HIAB is not backing itself up"
        assert notification.body =~ "confirm the recovery key once more"
        assert notification.link == "/settings?section=backups"
      end

      # Read and deleted, it does not come back.
      Repo.delete_all(Notification)
      :ok = Instance.ask_to_confirm_again()
      assert Repo.all(Notification) == []
    end

    test "is not asked for while nothing waits for it" do
      insert(:user, role: :admin)

      {:ok, _} = Instance.put_schedule(%{enabled: false})
      :ok = Instance.ask_to_confirm_again()
      {:ok, _} = Instance.put_schedule(%{enabled: true})

      :ok = Keys.mark_escrowed()
      :ok = Instance.ask_to_confirm_again()
      assert Repo.all(Notification) == []
    end

    test "is asked for once there is somebody to ask" do
      :ok = Instance.ask_to_confirm_again()
      insert(:user, role: :admin)
      :ok = Instance.ask_to_confirm_again()
      assert [_notification] = Repo.all(Notification)
    end

    test "still says that there was a key, so a missing one is not replaced", ctx do
      File.rm!(Keys.key_path())
      assert {:failed, message} = back_up_app!(ctx.deployment)
      assert message =~ "The recovery key is not on this machine any more"
      refute Keys.provisioned?()
    end
  end

  # The backup of HIAB that a schedule would have made fails, so somebody is told. One that
  # was quietly not made would be found out about on the day it was needed.
  describe "HIAB's scheduled backup" do
    setup do
      DumpDaemon.use!("a dump")
      insert(:user, role: :admin)
      :ok = Keys.mark_escrowed()
      Repo.update_all(Schedule, set: [next_run_at: ~U[2026-12-18 04:00:00Z]])
      :ok
    end

    for {what, lose, says} <- [
          {"gone", quote(do: File.rm!(Keys.key_path())), "not on this machine any more"},
          {"damaged", quote(do: File.write!(Keys.key_path(), "x")), "cannot read a key from it"},
          {"another one", quote(do: another_key!()), "not confirmed as stored"}
        ] do
      test "fails and tells the administrators when the key is #{what}", ctx do
        unquote(lose)

        assert %Backup{} = due = Instance.take_due_slot(~U[2026-12-18 04:00:00Z])
        {:ok, running} = Instance.start_run(due)
        {:ok, failed} = Instance.run(running)

        assert failed.status == :failed
        assert Failure.from_message(failed.error_message).summary =~ unquote(says)
        assert [%{title: "Backup failed: HIAB"}] = Repo.all(Notification)
        assert stored(ctx.backup_root) == []
      end
    end
  end

  describe "a key the operator asks for" do
    test "is made where the old one is missing, and has to be confirmed", ctx do
      :ok = Keys.mark_escrowed()
      old = Keys.fingerprint()
      File.rm!(Keys.key_path())

      new = Keys.generate!()
      assert Keys.fingerprint_of(new) != old
      refute Keys.escrowed?()
      assert {:completed, nil} = back_up_app!(ctx.deployment)
    end

    test "takes the place of a damaged file, which is kept" do
      File.write!(Keys.key_path(), "half a k")

      key = Keys.generate!()
      assert Keys.read() == {:ok, key}
      assert [aside] = Path.wildcard(Keys.key_path() <> ".unreadable-*")
      assert File.read!(aside) == "half a k"
    end

    test "is the one there is, when there is one" do
      assert {:ok, key} = Keys.read()
      assert Keys.generate!() == key
    end
  end

  test "two first backups at once make one key" do
    File.rm!(Keys.key_path())
    keys = 1..20 |> Task.async_stream(fn _ -> Keys.ensure!() end) |> Enum.uniq()
    assert [{:ok, key}] = keys
    assert Keys.read() == {:ok, key}
  end

  test "nothing that only reads makes a key" do
    File.rm!(Keys.key_path())

    for read <- [&Keys.bundle_key/0, &Keys.backup_master_key/0, &Keys.fingerprint/0],
        do: assert_raise(RuntimeError, ~r/There is no recovery key/, read)

    assert Keys.mark_escrowed() == {:error, :absent}
    refute Keys.provisioned?()
    assert Repo.aggregate(BackupJob, :count) == 0
  end
end
