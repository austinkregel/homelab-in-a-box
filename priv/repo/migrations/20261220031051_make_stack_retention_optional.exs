defmodule Homelab.Repo.Migrations.MakeStackRetentionOptional do
  use Ecto.Migration

  # A stack made of apps that were already there keeps data for as long as each of them says.
  def change do
    alter table(:observability_stacks) do
      modify :retention_days, :integer, null: true, from: {:integer, null: false}
    end
  end
end
