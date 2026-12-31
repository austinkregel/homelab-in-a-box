defmodule Homelab.Backups.Instance.Backup do
  @moduledoc """
  One backup of HIAB's own database and secrets.

  `helper_id` is the container the dump runs in, from before it is started until it has
  been removed, so one left behind by a crash can be found.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "instance_backups" do
    field :status, Ecto.Enum, values: [:pending, :running, :completed, :failed], default: :pending
    field :trigger, Ecto.Enum, values: [:manual, :scheduled], default: :manual
    field :scheduled_at, :utc_datetime
    field :started_at, :utc_datetime
    field :completed_at, :utc_datetime
    field :size_bytes, :integer
    field :error_message, :string

    # What reading the archive back needs. The destination holds a copy beside the archive.
    field :manifest, :map
    field :target_kind, :string
    # Where the archive is (`Homelab.Backups.TargetConfig.place/1`).
    field :destination, :string
    field :archive_key, :string

    # Why retention could not delete this backup's archive and will not try again.
    field :prune_blocked, :string

    field :helper_id, :string

    # `Homelab.Backups.Unfinished`.
    field :unfinished, :map

    # As a `Homelab.Backups.BackupJob`'s.
    field :archive_state, Ecto.Enum,
      values: [:present, :missing, :damaged, :other_key, :no_manifest, :unchecked],
      default: :unchecked

    timestamps()
  end
end
