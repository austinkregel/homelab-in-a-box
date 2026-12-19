defmodule Homelab.Backups.RestoreRun do
  @moduledoc """
  One restore of a backup: asked for, run by `Homelab.Services.BackupScheduler`, and
  ended as completed or failed. The work is `Homelab.Backups.Restore`.
  """

  use Ecto.Schema
  import Ecto.Query

  schema "backup_restores" do
    field :status, Ecto.Enum, values: [:pending, :running, :completed, :failed], default: :pending
    field :started_at, :utc_datetime
    field :completed_at, :utc_datetime
    field :error_message, :string

    belongs_to :backup_job, Homelab.Backups.BackupJob

    timestamps()
  end

  @doc "The ids of the backups with a restore waiting or running."
  def in_flight_backup_ids,
    do: from(r in __MODULE__, where: r.status in [:pending, :running], select: r.backup_job_id)
end
