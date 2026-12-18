defmodule Homelab.Backups.ScheduleTest do
  @moduledoc """
  A deployment backs up on its own once its schedule is on: daily at a UTC time of day.

  The schedule is a row, so it outlives the scheduler and the VM. A slot is taken once:
  a check that finds it due queues one scheduled run and moves the schedule to its next
  slot after now, so slots missed while HIAB was down run once. An app that already has
  a run queued or running skips that day, and the activity feed says so.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.BackupSchedule
  alias Homelab.BackupTarget
  alias Homelab.Services.ActivityLog
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor

  @moduletag :capture_log

  defp schedule!(deployment, time, opts \\ []) do
    {:ok, schedule} =
      Backups.put_schedule(deployment.id, %{
        enabled: Keyword.get(opts, :enabled, true),
        time_of_day: time
      })

    schedule
  end

  # Puts the schedule's next slot at `slot`, as if it had been set before `slot`.
  defp due_at!(schedule, slot) do
    schedule |> Ecto.Changeset.change(next_run_at: slot) |> Repo.update!()
  end

  defp jobs(deployment),
    do: Repo.all(from b in BackupJob, where: b.deployment_id == ^deployment.id)

  describe "put_schedule/2" do
    test "an enabled schedule's next slot is its UTC time of day after now" do
      deployment = insert(:deployment)
      now = DateTime.utc_now()

      schedule = schedule!(deployment, ~T[04:30:00])

      assert schedule.enabled
      assert schedule.next_run_at.hour == 4 and schedule.next_run_at.minute == 30
      assert DateTime.compare(schedule.next_run_at, now) == :gt
      assert DateTime.diff(schedule.next_run_at, now) <= 86_400
      assert Repo.get_by!(BackupSchedule, deployment_id: deployment.id).id == schedule.id
    end

    test "a disabled schedule has no next slot" do
      deployment = insert(:deployment)
      schedule!(deployment, ~T[04:30:00])

      schedule = schedule!(deployment, ~T[04:30:00], enabled: false)

      refute schedule.enabled
      assert schedule.next_run_at == nil
    end
  end

  describe "next_slot/2" do
    test "is today when the time is still ahead, tomorrow once it has passed" do
      assert BackupSchedule.next_slot(~T[04:00:00], ~U[2026-12-18 03:59:00Z]) ==
               ~U[2026-12-18 04:00:00Z]

      assert BackupSchedule.next_slot(~T[04:00:00], ~U[2026-12-18 04:00:00Z]) ==
               ~U[2026-12-19 04:00:00Z]

      assert BackupSchedule.next_slot(~T[04:00:00], ~U[2026-12-31 23:00:00Z]) ==
               ~U[2027-01-01 04:00:00Z]
    end
  end

  describe "take_due_schedules/1" do
    test "queues one scheduled run for a due slot and moves to the next slot" do
      deployment = insert(:deployment)
      now = ~U[2026-12-18 04:02:00Z]
      deployment |> schedule!(~T[04:00:00]) |> due_at!(~U[2026-12-18 04:00:00Z])

      assert [{:queued, job}] = Backups.take_due_schedules(now)

      assert job.trigger == :scheduled
      assert job.status == :pending
      assert job.scheduled_at == ~U[2026-12-18 04:00:00Z]

      assert Repo.get_by!(BackupSchedule, deployment_id: deployment.id).next_run_at ==
               ~U[2026-12-19 04:00:00Z]
    end

    test "a slot is taken once: the next check finds nothing due" do
      deployment = insert(:deployment)
      now = ~U[2026-12-18 04:02:00Z]
      deployment |> schedule!(~T[04:00:00]) |> due_at!(~U[2026-12-18 04:00:00Z])

      assert [{:queued, _job}] = Backups.take_due_schedules(now)
      assert [] = Backups.take_due_schedules(now)
      assert [] = Backups.take_due_schedules(DateTime.add(now, 3600))
      assert length(jobs(deployment)) == 1
    end

    test "slots missed while HIAB was down run once, not once per day missed" do
      deployment = insert(:deployment)
      deployment |> schedule!(~T[04:00:00]) |> due_at!(~U[2026-12-10 04:00:00Z])
      now = ~U[2026-12-18 09:00:00Z]

      assert [{:queued, _job}] = Backups.take_due_schedules(now)
      assert [] = Backups.take_due_schedules(now)

      assert length(jobs(deployment)) == 1

      assert Repo.get_by!(BackupSchedule, deployment_id: deployment.id).next_run_at ==
               ~U[2026-12-19 04:00:00Z]
    end

    test "a slot that has not come yet is left alone" do
      deployment = insert(:deployment)
      deployment |> schedule!(~T[04:00:00]) |> due_at!(~U[2026-12-18 04:00:00Z])

      assert [] = Backups.take_due_schedules(~U[2026-12-18 03:59:59Z])
      assert jobs(deployment) == []
    end

    test "a disabled schedule queues nothing" do
      deployment = insert(:deployment)
      schedule = schedule!(deployment, ~T[04:00:00], enabled: false)
      due_at!(schedule, ~U[2026-12-18 04:00:00Z])

      assert [] = Backups.take_due_schedules(~U[2026-12-18 05:00:00Z])
      assert jobs(deployment) == []
    end

    for status <- [:pending, :running] do
      test "an app with a run #{status} skips the day, and the activity feed says why" do
        template = insert(:app_template, name: "Skipper #{unquote(status)}")
        deployment = insert(:deployment, app_template: template)
        busy = insert(:backup_job, deployment: deployment, status: unquote(status))
        deployment |> schedule!(~T[04:00:00]) |> due_at!(~U[2026-12-18 04:00:00Z])
        Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

        assert [{:skipped, _schedule}] = Backups.take_due_schedules(~U[2026-12-18 04:01:00Z])

        assert [%BackupJob{id: id}] = jobs(deployment)
        assert id == busy.id

        assert Repo.get_by!(BackupSchedule, deployment_id: deployment.id).next_run_at ==
                 ~U[2026-12-19 04:00:00Z]

        assert_receive {:activity_event, %{level: :warn, message: message}}

        assert message ==
                 "Scheduled backup of Skipper #{unquote(status)} skipped: " <>
                   "a backup of it was already queued or running"
      end
    end
  end

  test "a job created as Back up now and the API create it is manual, whatever it asks for" do
    deployment = insert(:deployment)

    {:ok, job} =
      Backups.create_backup_job(%{
        "deployment_id" => deployment.id,
        "scheduled_at" => DateTime.utc_now(),
        "trigger" => "scheduled"
      })

    assert job.trigger == :manual
  end

  describe "the scheduler" do
    setup do
      BackupTarget.configure_local()
      :ok
    end

    test "runs a due schedule read from the database when it starts, to completion" do
      template = insert(:app_template, slug: "scheduled-run")
      deployment = insert(:deployment, app_template: template)
      BackupTarget.seed_service!(template.slug, %{"a.txt" => "data"})
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
      deployment |> schedule!(~T[04:00:00]) |> due_at!(past)
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic(deployment.id))

      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      BackupScheduler.check_now()

      assert [job] = await_completed(deployment)
      assert job.trigger == :scheduled
      assert job.archive_key =~ "scheduled-run/"

      next = Repo.get_by!(BackupSchedule, deployment_id: deployment.id).next_run_at
      assert DateTime.compare(next, DateTime.utc_now()) == :gt
    end
  end

  defp await_completed(deployment) do
    case jobs(deployment) do
      [%BackupJob{status: :completed}] = done ->
        done

      _other ->
        assert_receive {:backup_job_changed, _deployment_id}, 5_000
        await_completed(deployment)
    end
  end
end
