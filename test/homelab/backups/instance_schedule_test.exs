defmodule Homelab.Backups.InstanceScheduleTest do
  @moduledoc """
  HIAB backs itself up daily from the moment it can: a destination is chosen and the
  recovery key is stored. Old scheduled backups go by the counts the apps' go by, each with
  the manifest stored beside it.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups.{Instance, Keys, Retention, TargetConfig}
  alias Homelab.Backups.Instance.{Backup, Schedule}
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.FakeS3
  alias Homelab.Notifications.Notification
  alias Homelab.Services.ActivityLog
  alias Homelab.Settings

  @moduletag :capture_log

  @before_slot ~U[2026-12-18 03:00:00Z]
  @slot ~U[2026-12-18 04:00:00Z]
  @next_slot ~U[2026-12-19 04:00:00Z]

  setup do
    BackupTarget.configure_local(daemon: false)
    :ok = Keys.mark_escrowed()
    on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
  end

  defp next_slot, do: Instance.schedule().next_run_at
  defp waiting_on!(slot), do: Repo.update_all(Schedule, set: [next_run_at: slot])

  describe "the schedule" do
    test "is on, at 04:00 UTC, without anyone turning it on" do
      assert %Schedule{enabled: true, time_of_day: ~T[04:00:00]} = Instance.schedule()
      assert Instance.next_run_at(Instance.schedule(), @before_slot) == @slot
    end

    test "waits for a destination and a stored recovery key, then for its next slot" do
      :ok = Settings.delete("backup_recovery_key_escrowed")
      assert Instance.take_due_slot(@before_slot) == nil
      assert next_slot() == nil
      assert Instance.next_run_at(Instance.schedule(), @before_slot) == nil

      :ok = Keys.mark_escrowed()
      assert Instance.take_due_slot(@before_slot) == nil
      assert next_slot() == @slot
      assert Repo.all(Backup) == []
    end

    test "queues one run when its slot comes, and moves to the next" do
      waiting_on!(@slot)
      assert Instance.take_due_slot(@before_slot) == nil

      assert %Backup{trigger: :scheduled, status: :pending, scheduled_at: @slot} =
               Instance.take_due_slot(@slot)

      assert next_slot() == @next_slot
      assert Instance.take_due_slot(@slot) == nil
      assert [_one] = Instance.list_pending()
    end

    test "runs once for the slots that passed while HIAB was down" do
      waiting_on!(~U[2026-12-10 04:00:00Z])

      assert %Backup{} = Instance.take_due_slot(~U[2026-12-18 12:00:00Z])
      assert next_slot() == @next_slot
      assert [_one] = Repo.all(Backup)
    end

    test "skips a day whose slot finds a backup still going, and says so" do
      {:ok, going} = Instance.request_backup()
      waiting_on!(@slot)

      assert Instance.take_due_slot(@slot) == nil
      assert next_slot() == @next_slot
      assert Enum.map(Repo.all(Backup), & &1.id) == [going.id]
      assert Enum.any?(ActivityLog.recent(), &(&1.message =~ "Scheduled backup of HIAB skipped"))
    end

    test "gives up its slot when it is turned off or can no longer run" do
      waiting_on!(@slot)
      {:ok, schedule} = Instance.put_schedule(%{enabled: false})
      assert schedule.next_run_at == nil
      assert Instance.take_due_slot(@slot) == nil

      {:ok, _} = Instance.put_schedule(%{enabled: true})
      waiting_on!(@slot)
      BackupTarget.unconfigure()
      assert Instance.take_due_slot(@slot) == nil
      assert next_slot() == nil
      assert Repo.all(Backup) == []
    end

    test "keeps its slot through a save that changes nothing" do
      waiting_on!(@slot)
      {:ok, _} = Instance.put_schedule(%{enabled: true, time_of_day: ~T[04:00:00]})
      assert next_slot() == @slot

      {:ok, _} = Instance.put_schedule(%{time_of_day: ~T[05:00:00]})
      assert next_slot() == nil
      assert Instance.next_run_at(Instance.schedule(), @before_slot) == ~U[2026-12-18 05:00:00Z]
    end
  end

  describe "old scheduled backups" do
    setup do
      s3 = FakeS3.start!(prefix: "")
      FakeS3.configure!(s3)
      Settings.set(Retention.settings_keys().daily, "2")
      Settings.set(Retention.settings_keys().weekly, "1")

      on_exit(fn ->
        for {_kind, key} <- Retention.settings_keys(), do: Settings.evict(key)
      end)

      %{s3: s3}
    end

    defp stored!(s3, day, attrs \\ []) do
      at = DateTime.new!(day, ~T[04:01:00])
      key = "_homelab/#{Calendar.strftime(at, "%Y%m%dT%H%M%SZ")}-1"

      Agent.update(s3.store, fn state ->
        objects = Map.merge(state.objects, %{key => "archive", (key <> ".manifest") => "{}"})
        %{state | objects: objects}
      end)

      Repo.insert!(
        struct!(
          %Backup{
            status: :completed,
            trigger: :scheduled,
            scheduled_at: at,
            completed_at: at,
            archive_key: key,
            target_kind: "s3"
          },
          attrs
        )
      )
    end

    defp ids, do: Backup |> Repo.all() |> Enum.map(& &1.id) |> Enum.sort()

    test "are deleted past the counts, each with its manifest", %{s3: s3} do
      _old = stored!(s3, ~D[2026-12-15])
      kept = for day <- [~D[2026-12-16], ~D[2026-12-17]], do: stored!(s3, day)

      assert [{:deleted, _}] = Instance.prune()
      assert ids() == Enum.map(kept, & &1.id)

      assert FakeS3.keys(s3) ==
               Enum.flat_map(kept, &[&1.archive_key, &1.archive_key <> ".manifest"])
    end

    test "are deleted after a scheduled backup, not after one asked for", %{s3: s3} do
      DumpDaemon.use!("a dump")
      start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
      old = stored!(s3, ~D[2026-12-01])
      for day <- [~D[2026-12-08], ~D[2026-12-09]], do: stored!(s3, day)

      {:ok, asked} = Instance.request_backup()
      {:ok, running} = Instance.start_run(asked)
      {:ok, _} = Instance.run(running)
      assert old.id in ids()

      waiting_on!(@slot)
      {:ok, running} = @slot |> Instance.take_due_slot() |> Instance.start_run()
      {:ok, scheduled} = Instance.run(running)

      refute old.id in ids()
      assert asked.id in ids() and scheduled.id in ids()
    end

    test "stay when they are at another destination, which is said once", %{s3: s3} do
      insert(:user, role: :admin)
      elsewhere = stored!(s3, ~D[2026-12-15], target_kind: "local_disk")
      for day <- [~D[2026-12-16], ~D[2026-12-17]], do: stored!(s3, day)

      assert [{:blocked, _}] = Instance.prune()
      assert Repo.get(Backup, elsewhere.id).prune_blocked =~ "the destination is now"
      assert [%{title: "Backup kept: HIAB", body: body}] = Repo.all(Notification)
      assert body =~ "2026-12-15 04:01 UTC"

      assert Instance.prune() == []
      assert length(FakeS3.keys(s3)) == 6
    end

    test "stay, archive and record, when the destination refuses, and are tried again", %{s3: s3} do
      insert(:user, role: :admin)
      old = stored!(s3, ~D[2026-12-15])
      for day <- [~D[2026-12-16], ~D[2026-12-17]], do: stored!(s3, day)

      FakeS3.refuse(s3, fn method, _key -> method == "DELETE" end)
      assert [{:failed, _, _}] = Instance.prune()
      assert old.id in ids()
      assert [%{title: "Backup not deleted: HIAB"}] = Repo.all(Notification)

      FakeS3.refuse(s3, fn _method, _key -> false end)
      assert [{:deleted, _}] = Instance.prune()
      refute old.archive_key in FakeS3.keys(s3)
    end
  end

  test "a destination that is chosen but incomplete does not stop the schedule" do
    Settings.set(TargetConfig.settings_keys().root, "")
    waiting_on!(@slot)
    assert %Backup{} = Instance.take_due_slot(@slot)
  end
end
