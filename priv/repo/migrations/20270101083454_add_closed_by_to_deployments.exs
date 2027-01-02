defmodule Homelab.Repo.Migrations.AddClosedByToDeployments do
  use Ecto.Migration

  def change do
    alter table(:deployments) do
      add :closed_by_id, references(:deployments, on_delete: :nilify_all)
    end

    # For the rows that name an app that is deleted.
    create index(:deployments, [:closed_by_id])
  end
end
