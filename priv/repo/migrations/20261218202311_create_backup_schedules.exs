defmodule Homelab.Repo.Migrations.CreateBackupSchedules do
  use Ecto.Migration

  # One row per deployment whose backups recur. `next_run_at` is the next slot, so a run
  # missed while the app was down is found due once on the next check, however many
  # slots it missed.
  def change do
    create table(:backup_schedules) do
      add :deployment_id, references(:deployments, on_delete: :delete_all), null: false
      add :enabled, :boolean, null: false, default: false
      add :time_of_day, :time, null: false
      add :next_run_at, :utc_datetime

      timestamps()
    end

    create unique_index(:backup_schedules, [:deployment_id])
    create index(:backup_schedules, [:enabled, :next_run_at])
  end
end
