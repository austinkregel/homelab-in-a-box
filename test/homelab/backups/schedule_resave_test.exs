defmodule Homelab.Backups.ScheduleResaveTest do
  @moduledoc """
  Saving a schedule again must not lose the slot it is waiting on. A save that changes
  neither the time of day nor whether it is on leaves `next_run_at` where it was; a save
  that changes the time places the slot again; turning it off drops the slot, and
  turning it on places a new one after now.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.BackupSchedule

  @moduletag :capture_log

  defp save!(deployment, time, enabled) do
    {:ok, schedule} =
      Backups.put_schedule(deployment.id, %{enabled: enabled, time_of_day: time})

    schedule
  end

  defp due_at!(schedule, slot) do
    schedule |> Ecto.Changeset.change(next_run_at: slot) |> Repo.update!()
  end

  defp jobs(deployment),
    do: Repo.all(from b in BackupJob, where: b.deployment_id == ^deployment.id)

  defp stored(deployment), do: Repo.get_by!(BackupSchedule, deployment_id: deployment.id)

  # A slot one minute ago, truncated to the minute the way a slot is, with its time of day.
  defp past_slot do
    slot = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    slot = %{slot | second: 0}
    {slot, DateTime.to_time(slot)}
  end

  test "saving an enabled schedule unchanged after its slot came due still runs that slot" do
    deployment = insert(:deployment)
    {slot, time} = past_slot()
    deployment |> save!(time, true) |> due_at!(slot)

    save!(deployment, time, true)

    assert stored(deployment).next_run_at == slot
    assert [{:queued, job}] = Backups.take_due_schedules(DateTime.utc_now())
    assert job.scheduled_at == slot
    assert [%BackupJob{trigger: :scheduled}] = jobs(deployment)
  end

  test "saving an enabled schedule unchanged before its slot leaves the slot where it was" do
    deployment = insert(:deployment)
    slot = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
    slot = %{slot | second: 0}
    deployment |> save!(DateTime.to_time(slot), true) |> due_at!(slot)

    save!(deployment, DateTime.to_time(slot), true)

    assert stored(deployment).next_run_at == slot
  end

  test "changing the time of day places the slot again after now" do
    deployment = insert(:deployment)
    {slot, time} = past_slot()
    deployment |> save!(time, true) |> due_at!(slot)
    other = Time.add(time, 7200)

    schedule = save!(deployment, other, true)

    assert DateTime.compare(schedule.next_run_at, DateTime.utc_now()) == :gt
    assert DateTime.to_time(schedule.next_run_at) == Time.truncate(other, :second)
    assert [] = Backups.take_due_schedules(DateTime.utc_now())
    assert jobs(deployment) == []
  end

  test "turning a schedule off drops its slot" do
    deployment = insert(:deployment)
    {slot, time} = past_slot()
    deployment |> save!(time, true) |> due_at!(slot)

    schedule = save!(deployment, time, false)

    assert schedule.next_run_at == nil
    assert [] = Backups.take_due_schedules(DateTime.utc_now())
    assert jobs(deployment) == []
  end

  test "a slot that came due while the schedule was off does not run when it is turned on" do
    deployment = insert(:deployment)
    {slot, time} = past_slot()
    deployment |> save!(time, true) |> due_at!(slot)
    save!(deployment, time, false)

    schedule = save!(deployment, time, true)

    assert DateTime.compare(schedule.next_run_at, DateTime.utc_now()) == :gt
    assert [] = Backups.take_due_schedules(DateTime.utc_now())
    assert jobs(deployment) == []
  end

  test "saving a disabled schedule unchanged leaves it without a slot" do
    deployment = insert(:deployment)
    {_slot, time} = past_slot()
    save!(deployment, time, false)

    schedule = save!(deployment, time, false)

    assert schedule.next_run_at == nil
  end
end
