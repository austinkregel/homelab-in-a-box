defmodule Homelab.Repo.Migrations.AddTriggerAndPruneBlockToBackupJobs do
  use Ecto.Migration

  # `trigger` says what started a run. Retention prunes only scheduled runs, and every
  # row written before schedules existed was started by hand, hence the default.
  #
  # `prune_blocked` says why retention could not delete a run's archive and will not
  # try again: the configured destination does not hold it.
  def change do
    alter table(:backup_jobs) do
      add :trigger, :string, null: false, default: "manual"
      add :prune_blocked, :text
    end

    create index(:backup_jobs, [:deployment_id, :trigger, :status])
  end
end
