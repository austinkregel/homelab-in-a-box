defmodule Homelab.Repo.Migrations.NoteUnfinishedArchivesOfBackupJobs do
  use Ecto.Migration

  # Where a run is writing its archive, until that is whole or taken away again
  # (`Homelab.Backups.Unfinished`).
  def change do
    alter table(:backup_jobs) do
      add :unfinished, :map
    end
  end
end
