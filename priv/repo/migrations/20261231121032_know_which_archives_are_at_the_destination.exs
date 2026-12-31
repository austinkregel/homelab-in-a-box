defmodule Homelab.Repo.Migrations.KnowWhichArchivesAreAtTheDestination do
  use Ecto.Migration

  # Whether a completed backup's archive was at the destination when HIAB last looked
  # (`Homelab.Backups.Inventory`). It has not looked for any yet.
  def change do
    for table <- [:backup_jobs, :instance_backups] do
      alter table(table) do
        add :archive_state, :string, null: false, default: "unchecked"
      end
    end

    # Archives whose record an operator deleted. They stay at the destination, and are not
    # to be recorded again when HIAB finds them there.
    create table(:forgotten_archives) do
      add :archive_key, :string, null: false

      timestamps(updated_at: false)
    end

    create unique_index(:forgotten_archives, [:archive_key])
  end
end
