defmodule Homelab.Repo.Migrations.CreateBackupHoldsMountsAndRestores do
  use Ecto.Migration

  def change do
    create table(:backup_holds) do
      add :kind, :string, null: false
      add :deployment_ids, {:array, :bigint}, null: false
      add :workloads, {:array, :map}, null: false, default: []
      add :helpers, {:array, :string}, null: false, default: []
      add :restore, :map
      add :released_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:backup_holds, [:released_at])

    create table(:backup_mounts) do
      add :deployment_id, references(:deployments, on_delete: :delete_all), null: false
      add :container_path, :text, null: false
      add :source, :text, null: false
      add :storage, :string, null: false
      add :filesystem, :string, null: false

      timestamps()
    end

    create unique_index(:backup_mounts, [:deployment_id, :container_path])

    create table(:backup_restores) do
      add :backup_job_id, references(:backup_jobs, on_delete: :delete_all), null: false
      add :status, :string, null: false, default: "pending"
      add :started_at, :utc_datetime
      add :completed_at, :utc_datetime
      add :error_message, :text

      timestamps()
    end

    create index(:backup_restores, [:backup_job_id])
    create index(:backup_restores, [:status])
  end
end
