defmodule Homelab.Backups.Instance.Schedule do
  @moduledoc """
  When HIAB backs itself up: daily at `time_of_day` (UTC), while `enabled`. One row, made
  by the migration.

  `next_run_at` is the slot the schedule is waiting on. It is empty while the schedule is
  off, and until there is a destination and the recovery key is stored
  (`Homelab.Backups.Instance.ready/0`), so a schedule that starts running does so at its
  next slot rather than for one that has passed.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias Homelab.Backups.BackupSchedule

  @type t :: %__MODULE__{}

  schema "instance_backup_schedules" do
    field :enabled, :boolean, default: true
    field :time_of_day, :time
    field :next_run_at, :utc_datetime

    timestamps()
  end

  @doc """
  Sets whether the schedule is on and its UTC time of day. A change to either gives up the
  slot the schedule is waiting on; `Homelab.Backups.Instance.take_due_slot/1` places the
  next one. A save that changes neither keeps it.
  """
  def changeset(schedule, attrs) do
    changeset =
      schedule
      |> cast(attrs, [:enabled, :time_of_day])
      |> validate_required([:enabled, :time_of_day])

    if changeset.changes == %{}, do: changeset, else: put_change(changeset, :next_run_at, nil)
  end

  @doc "The first slot after `now`."
  def next_slot(%__MODULE__{time_of_day: time}, %DateTime{} = now),
    do: BackupSchedule.next_slot(time, now)
end
