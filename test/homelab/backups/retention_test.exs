defmodule Homelab.Backups.RetentionTest do
  @moduledoc """
  Retention deletes a deployment's surplus scheduled backups, archive first, then record.

  Only an app whose schedule is on, only runs the schedule started, and only past the
  newest per UTC day (7 days that have one, by default) and per ISO week (4 weeks).
  A deletion that fails keeps its record and is reported; a backup whose archive the
  configured destination does not hold is marked, reported once, and left alone.
  """
  use Homelab.DataCase, async: false
  use ExUnitProperties

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.RestoreRun
  alias Homelab.Backups.Retention
  alias Homelab.Backups.TargetConfig
  alias Homelab.BackupTarget
  alias Homelab.Notifications.Notification
  alias Homelab.Services.ActivityLog
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor
  alias Homelab.Settings

  @moduletag :capture_log

  defp job(id, completed_at), do: %BackupJob{id: id, completed_at: completed_at}

  defp ids(jobs), do: jobs |> Enum.map(& &1.id) |> Enum.sort()

  describe "partition/2" do
    test "keeps the newest per day for the latest days that have one" do
      jobs = [
        job(1, ~U[2026-12-18 04:00:00Z]),
        job(2, ~U[2026-12-18 12:00:00Z]),
        job(3, ~U[2026-12-17 04:00:00Z]),
        job(4, ~U[2026-12-10 04:00:00Z]),
        job(5, ~U[2026-12-09 04:00:00Z])
      ]

      {keep, prune} = Retention.partition(jobs, %{daily: 3, weekly: 0})

      assert ids(keep) == [2, 3, 4]
      assert ids(prune) == [1, 5]
    end

    test "keeps the newest per ISO week for the latest weeks that have one, beside the dailies" do
      # Mondays to Sundays: Dec 14-20, Dec 7-13, Nov 30-Dec 6, Nov 23-29, Nov 16-22.
      jobs = [
        job(1, ~U[2026-12-18 04:00:00Z]),
        job(2, ~U[2026-12-17 04:00:00Z]),
        job(3, ~U[2026-12-13 04:00:00Z]),
        job(4, ~U[2026-12-07 04:00:00Z]),
        job(5, ~U[2026-12-06 04:00:00Z]),
        job(6, ~U[2026-11-24 04:00:00Z]),
        job(7, ~U[2026-11-20 04:00:00Z])
      ]

      {keep, prune} = Retention.partition(jobs, %{daily: 1, weekly: 4})

      # Daily: 1. Weekly: 1 (Dec 14-20), 3 (Dec 7-13), 5 (Nov 30-Dec 6), 6 (Nov 23-29).
      assert ids(keep) == [1, 3, 5, 6]
      assert ids(prune) == [2, 4, 7]
    end

    test "a schedule that stopped for months keeps its last backups" do
      jobs = for day <- 1..10, do: job(day, DateTime.new!(Date.new!(2026, 1, day), ~T[04:00:00]))

      {keep, _prune} = Retention.partition(jobs, %{daily: 7, weekly: 0})

      assert ids(keep) == Enum.to_list(4..10)
    end

    # One a day, of which the newest three are from after the disk was swapped.
    test "backups that cannot be restored take no place of ones that can" do
      jobs = fn state ->
        for day <- 1..13 do
          job = job(day, DateTime.new!(Date.new!(2026, 1, 13 - day + 1), ~T[04:00:00]))
          %{job | archive_state: if(day in 4..8, do: state, else: :present)}
        end
      end

      counts = %{daily: 5, weekly: 0}

      for state <- [:missing, :damaged, :other_key] do
        {keep, prune} = Retention.partition(jobs.(state), counts)
        assert ids(keep) == [1, 2, 3, 4, 5, 9, 10], inspect(state)
        assert ids(prune) == [6, 7, 8, 11, 12, 13], inspect(state)
      end

      for state <- [:present, :unchecked, :no_manifest] do
        {keep, _prune} = Retention.partition(jobs.(state), counts)
        assert ids(keep) == [1, 2, 3, 4, 5], inspect(state)
      end
    end

    test "one that is damaged does not hide another of its day or week" do
      jobs = [
        %{job(1, ~U[2026-12-18 12:00:00Z]) | archive_state: :damaged},
        job(2, ~U[2026-12-18 04:00:00Z]),
        %{job(3, ~U[2026-12-11 12:00:00Z]) | archive_state: :damaged},
        job(4, ~U[2026-12-10 12:00:00Z])
      ]

      {keep, _prune} = Retention.partition(jobs, %{daily: 1, weekly: 2})
      assert ids(keep) == [1, 2, 3, 4]
    end

    # What was kept when a state made no difference, and could be restored.
    property "keeps every backup it would have kept with all of them whole" do
      check all(
              days <- list_of(tuple({integer(0..60), member_of([:present, :damaged, :missing])})),
              daily <- integer(1..8),
              weekly <- integer(0..5)
            ) do
        jobs =
          for {{day, state}, id} <- Enum.with_index(days, 1) do
            %{job(id, DateTime.add(~U[2026-12-31 04:00:00Z], -day, :day)) | archive_state: state}
          end

        counts = %{daily: daily, weekly: weekly}
        {kept, _} = Retention.partition(jobs, counts)

        {before, _} =
          jobs |> Enum.map(&%{&1 | archive_state: :present}) |> Retention.partition(counts)

        assert ids(before) -- ids(kept) == []
      end
    end
  end

  describe "keep_counts/0 and parse_count/2" do
    test "are 7 daily and 4 weekly until set" do
      assert Retention.keep_counts() == %{daily: 7, weekly: 4}
    end

    test "read the stored settings" do
      put_counts("2", "0")
      assert Retention.keep_counts() == %{daily: 2, weekly: 0}
    end

    test "accept daily from 1 and weekly from 0, whole numbers only" do
      assert Retention.parse_count(:daily, "1") == {:ok, 1}
      assert {:error, _} = Retention.parse_count(:daily, "0")
      assert Retention.parse_count(:weekly, "0") == {:ok, 0}
      assert {:error, _} = Retention.parse_count(:weekly, "-1")
      assert {:error, _} = Retention.parse_count(:daily, "2.5")
      assert {:error, _} = Retention.parse_count(:daily, "")
    end
  end

  describe "prune/1 on a local disk" do
    setup do
      paths = BackupTarget.configure_local()
      admin = insert(:user, role: :admin)
      template = insert(:app_template, name: "Pruned", slug: "pruned")
      deployment = insert(:deployment, app_template: template)
      put_counts("2", "0")

      Map.merge(paths, %{deployment: deployment, admin: admin})
    end

    test "deletes surplus scheduled archives and their records, and keeps the rest", ctx do
      schedule_on(ctx.deployment)

      [newest, second, third, fourth] =
        for day <- [18, 17, 16, 15], do: archived(ctx, :scheduled, day)

      results = Retention.prune(ctx.deployment.id)

      assert ids(for {:deleted, job} <- results, do: job) == ids([third, fourth])

      for job <- [newest, second] do
        assert Repo.get(BackupJob, job.id)
        assert File.dir?(Path.join(ctx.backup_root, job.archive_key))
      end

      for job <- [third, fourth] do
        refute Repo.get(BackupJob, job.id)
        refute File.exists?(Path.join(ctx.backup_root, job.archive_key))
      end
    end

    test "never deletes a backup made with Back up now", ctx do
      schedule_on(ctx.deployment)
      manual = for day <- [1, 2, 3], do: archived(ctx, :manual, day)
      for day <- [18, 17], do: archived(ctx, :scheduled, day)

      assert Retention.prune(ctx.deployment.id) == []

      for job <- manual do
        assert Repo.get(BackupJob, job.id)
        assert File.dir?(Path.join(ctx.backup_root, job.archive_key))
      end
    end

    test "keeps a surplus backup while it is being restored, and deletes it after", ctx do
      schedule_on(ctx.deployment)
      [_, _, third] = for day <- [18, 17, 16], do: archived(ctx, :scheduled, day)
      restore = Repo.insert!(%RestoreRun{backup_job_id: third.id, status: :running})

      assert Retention.prune(ctx.deployment.id) == []
      assert File.dir?(Path.join(ctx.backup_root, third.archive_key))

      Repo.update!(Ecto.Changeset.change(restore, status: :completed))
      assert [{:deleted, %{id: id}}] = Retention.prune(ctx.deployment.id)
      assert id == third.id
    end

    test "touches nothing for an app whose schedule is off", ctx do
      jobs = for day <- [18, 17, 16, 15], do: archived(ctx, :scheduled, day)

      {:ok, _} =
        Backups.put_schedule(ctx.deployment.id, %{enabled: false, time_of_day: ~T[04:00:00]})

      assert Retention.prune(ctx.deployment.id) == :not_scheduled

      for job <- jobs, do: assert(Repo.get(BackupJob, job.id))
    end

    test "touches nothing for an app with no schedule", ctx do
      jobs = for day <- [18, 17, 16, 15], do: archived(ctx, :scheduled, day)

      assert Retention.prune(ctx.deployment.id) == :not_scheduled

      for job <- jobs, do: assert(Repo.get(BackupJob, job.id))
    end

    test "a backup written to another kind of destination is marked, reported once, and kept",
         ctx do
      schedule_on(ctx.deployment)
      for day <- [18, 17], do: archived(ctx, :scheduled, day)
      elsewhere = archived(ctx, :scheduled, 10, target_kind: "s3")
      Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

      assert [{:blocked, _}] = Retention.prune(ctx.deployment.id)

      kept = Repo.get!(BackupJob, elsewhere.id)

      assert kept.prune_blocked ==
               "It was written to S3-compatible storage, and the destination is now Local disk."

      assert_receive {:activity_event, %{level: :error, message: message}}
      assert message =~ "Retention can't delete the backup of Pruned"
      assert [notification] = notifications(ctx.admin)
      assert notification.title == "Backup kept: Pruned"

      assert Retention.prune(ctx.deployment.id) == []
      assert length(notifications(ctx.admin)) == 1
      assert Repo.get(BackupJob, elsewhere.id)
    end

    test "a backup whose archive is not at the destination is marked and kept", ctx do
      schedule_on(ctx.deployment)
      for day <- [18, 17], do: archived(ctx, :scheduled, day)
      gone = archived(ctx, :scheduled, 10)
      File.rm_rf!(Path.join(ctx.backup_root, gone.archive_key))

      assert [{:blocked, _}] = Retention.prune(ctx.deployment.id)

      assert Repo.get!(BackupJob, gone.id).prune_blocked ==
               "Its archive is not at the configured destination (Local disk)."
    end

    test "after a scheduled run completes, the scheduler prunes the app", ctx do
      schedule_on(ctx.deployment)
      for day <- [17, 16], do: archived(ctx, :scheduled, day)
      oldest = archived(ctx, :scheduled, 15)
      BackupTarget.seed_service!("pruned", %{"a.txt" => "data"})

      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)

      Homelab.Backups.BackupSchedule
      |> Repo.get_by!(deployment_id: ctx.deployment.id)
      |> Ecto.Changeset.change(next_run_at: past)
      |> Repo.update!()

      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic(ctx.deployment.id))
      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      BackupScheduler.check_now()

      await(fn -> Repo.get(BackupJob, oldest.id) == nil end)
      refute File.exists?(Path.join(ctx.backup_root, oldest.archive_key))
    end
  end

  describe "prune/1 when the destination fails a deletion" do
    setup do
      bypass = Bypass.open()
      keys = TargetConfig.settings_keys()

      settings = [
        {keys.kind, "s3"},
        {keys.s3.endpoint, "http://localhost:#{bypass.port}"},
        {keys.s3.bucket, "b"},
        {keys.s3.access_key_id, "key"},
        {keys.s3.secret_access_key, "secret"}
      ]

      for {key, value} <- settings, do: Settings.set(key, value, category: "backups")
      on_exit(fn -> for {key, _} <- settings, do: Settings.evict(key) end)

      Bypass.stub(bypass, "HEAD", "/b/failing/:stamp", fn conn ->
        Plug.Conn.resp(conn, 200, "")
      end)

      Bypass.stub(bypass, "DELETE", "/b/failing/:stamp", fn conn ->
        Plug.Conn.resp(conn, 403, "<Error>AccessDenied</Error>")
      end)

      put_counts("1", "0")
      admin = insert(:user, role: :admin)
      template = insert(:app_template, name: "Failing", slug: "failing")
      deployment = insert(:deployment, app_template: template)
      schedule_on(deployment)

      {:ok, deployment: deployment, admin: admin}
    end

    test "keeps the record and reports the failure on the feed and to admins, every pass", ctx do
      insert_scheduled(ctx.deployment, "failing/20261218T040000Z", ~U[2026-12-18 04:01:00Z], "s3")

      old =
        insert_scheduled(
          ctx.deployment,
          "failing/20261217T040000Z",
          ~U[2026-12-17 04:01:00Z],
          "s3"
        )

      Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

      assert [{:failed, _job, {:delete_failed, 403, _body}}] = Retention.prune(ctx.deployment.id)

      kept = Repo.get!(BackupJob, old.id)
      assert kept.prune_blocked == nil

      assert_receive {:activity_event, %{level: :error, message: message}}
      assert message =~ "Deleting the backup of Failing from 2026-12-17 04:01 UTC failed"
      assert [notification] = notifications(ctx.admin)
      assert notification.title == "Backup not deleted: Failing"

      assert [{:failed, _job, _reason}] = Retention.prune(ctx.deployment.id)
      assert length(notifications(ctx.admin)) == 2
    end
  end

  defp put_counts(daily, weekly) do
    keys = Retention.settings_keys()
    Settings.set(keys.daily, daily, category: "backups")
    Settings.set(keys.weekly, weekly, category: "backups")

    on_exit(fn ->
      Settings.evict(keys.daily)
      Settings.evict(keys.weekly)
    end)
  end

  defp schedule_on(deployment) do
    {:ok, _} = Backups.put_schedule(deployment.id, %{enabled: true, time_of_day: ~T[04:00:00]})
  end

  # A completed run with a real archive directory at the local destination.
  defp archived(ctx, trigger, day, opts \\ []) do
    completed_at = DateTime.new!(Date.new!(2026, 12, day), ~T[04:01:00])
    key = "pruned/#{Calendar.strftime(completed_at, "%Y%m%dT%H%M%SZ")}-#{trigger}"
    frames = Path.join([ctx.backup_root, key, "frames"])
    File.mkdir_p!(frames)
    File.write!(Path.join(frames, "00000000"), "frame")

    insert(:backup_job,
      deployment: ctx.deployment,
      status: :completed,
      trigger: trigger,
      scheduled_at: completed_at,
      started_at: completed_at,
      completed_at: completed_at,
      archive_key: key,
      snapshot_id: key,
      target_kind: Keyword.get(opts, :target_kind, "local_disk")
    )
  end

  defp insert_scheduled(deployment, key, completed_at, kind) do
    insert(:backup_job,
      deployment: deployment,
      status: :completed,
      trigger: :scheduled,
      scheduled_at: completed_at,
      started_at: completed_at,
      completed_at: completed_at,
      archive_key: key,
      snapshot_id: key,
      target_kind: kind
    )
  end

  defp notifications(user) do
    Repo.all(from n in Notification, where: n.user_id == ^user.id, order_by: n.id)
  end

  defp await(condition), do: await(condition, condition.())

  defp await(_condition, true), do: :ok

  defp await(condition, false) do
    assert_receive {:backup_job_changed, _deployment_id}, 5_000
    await(condition)
  end
end
