defmodule Homelab.Repo.Migrations.CreateSetAsideContainers do
  use Ecto.Migration

  def change do
    create table(:set_aside_containers, primary_key: false) do
      add :container_id, :string, primary_key: true
      add :name, :string, null: false
      add :restart_policy, :map, null: false

      timestamps()
    end

    create index(:set_aside_containers, [:name])
  end
end
