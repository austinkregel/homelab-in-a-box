defmodule Homelab.Repo.Migrations.CreateObservabilityStacks do
  use Ecto.Migration

  def change do
    create table(:observability_stacks) do
      # Always true, and unique: HIAB has one stack or none.
      add :singleton, :boolean, null: false, default: true
      add :tenant_id, references(:tenants, on_delete: :delete_all), null: false
      add :enabled, :boolean, null: false, default: true
      add :retention_days, :integer, null: false
      add :linked_by_id, references(:users, on_delete: :nilify_all)

      timestamps(type: :utc_datetime)
    end

    create unique_index(:observability_stacks, [:singleton])
    create constraint(:observability_stacks, :singleton_is_true, check: "singleton")
    create index(:observability_stacks, [:tenant_id])
    create index(:observability_stacks, [:linked_by_id])

    create table(:observability_stack_members) do
      add :stack_id, references(:observability_stacks, on_delete: :delete_all), null: false
      add :deployment_id, references(:deployments, on_delete: :delete_all), null: false
      add :role, :string, null: false
      # SHA-256 of the configuration files last written for this member.
      add :config_digest, :string

      timestamps(type: :utc_datetime)
    end

    create unique_index(:observability_stack_members, [:stack_id, :role])
    create unique_index(:observability_stack_members, [:deployment_id])
  end
end
