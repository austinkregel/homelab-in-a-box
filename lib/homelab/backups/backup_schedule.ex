defmodule Homelab.Backups.BackupSchedule do
  @moduledoc """
  When a deployment backs up on its own: daily at `time_of_day` (UTC), while `enabled`.

  `next_run_at` is the next slot a run is due at, kept on the row so the schedule
  survives a restart, and so a run missed while HIAB was down is found due once rather
  than once per missed day: taking a slot moves `next_run_at` to the first slot after
  now.
  """
  use Ecto.Schema
  import Ecto.Changeset

  schema "backup_schedules" do
    field :enabled, :boolean, default: false
    field :time_of_day, :time
    field :next_run_at, :utc_datetime

    belongs_to :deployment, Homelab.Deployments.Deployment

    timestamps()
  end

  @doc """
  Sets whether the schedule is on and its UTC time of day. `now` places the next slot:
  the first `time_of_day` after it while enabled, none while disabled.
  """
  def changeset(schedule, attrs, %DateTime{} = now) do
    schedule
    |> cast(attrs, [:enabled, :time_of_day])
    |> validate_required([:enabled, :time_of_day])
    |> put_next_run_at(now)
    |> foreign_key_constraint(:deployment_id)
    |> unique_constraint(:deployment_id)
  end

  defp put_next_run_at(%Ecto.Changeset{valid?: false} = changeset, _now), do: changeset

  defp put_next_run_at(changeset, now) do
    next =
      if get_field(changeset, :enabled),
        do: next_slot(get_field(changeset, :time_of_day), now)

    put_change(changeset, :next_run_at, next)
  end

  @doc "The first `time_of_day` (UTC) strictly after `now`."
  def next_slot(%Time{} = time_of_day, %DateTime{} = now) do
    time = time_of_day |> Time.truncate(:second) |> Map.put(:second, 0)
    today = DateTime.new!(DateTime.to_date(now), time, "Etc/UTC")

    if DateTime.compare(today, now) == :gt,
      do: today,
      else: DateTime.add(today, 1, :day)
  end
end
