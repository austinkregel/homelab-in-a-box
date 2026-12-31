defmodule Homelab.Repo.Migrations.CreateInstanceBackups do
  use Ecto.Migration

  # The backups of HIAB's own database and secrets, and the one schedule they run on.
  # `backup_jobs` and `backup_schedules` each belong to a deployment, which these do not.
  def change do
    create table(:instance_backups) do
      add :status, :string, null: false, default: "pending"
      add :trigger, :string, null: false, default: "manual"
      add :scheduled_at, :utc_datetime, null: false
      add :started_at, :utc_datetime
      add :completed_at, :utc_datetime
      add :size_bytes, :bigint
      add :error_message, :text
      add :manifest, :map
      add :target_kind, :string
      add :destination, :text
      add :archive_key, :string
      add :prune_blocked, :text
      add :helper_id, :string
      add :unfinished, :map

      timestamps()
    end

    # At most one run is waiting or running.
    create unique_index(:instance_backups, ["(true)"],
             where: "status IN ('pending', 'running')",
             name: :instance_backups_in_flight_index
           )

    create table(:instance_backup_schedules) do
      add :enabled, :boolean, null: false, default: true
      add :time_of_day, :time, null: false, default: "04:00:00"
      add :next_run_at, :utc_datetime

      timestamps()
    end

    # One row, made here, so there is always a schedule to read.
    create unique_index(:instance_backup_schedules, ["(true)"],
             name: :instance_backup_schedules_singleton_index
           )

    execute(
      "INSERT INTO instance_backup_schedules (inserted_at, updated_at) VALUES (now(), now())",
      ""
    )
  end
end
