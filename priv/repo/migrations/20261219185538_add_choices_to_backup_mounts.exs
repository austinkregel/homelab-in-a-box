defmodule Homelab.Repo.Migrations.AddChoicesToBackupMounts do
  use Ecto.Migration

  def change do
    alter table(:backup_mounts) do
      add :kind, :string
      add :left_out, :boolean, null: false, default: false
      add :question, :string
      add :found, :string

      # A mount can be left out before HIAB has looked behind it.
      modify :storage, :string, null: true, from: {:string, null: false}
      modify :filesystem, :string, null: true, from: {:string, null: false}
    end
  end
end
