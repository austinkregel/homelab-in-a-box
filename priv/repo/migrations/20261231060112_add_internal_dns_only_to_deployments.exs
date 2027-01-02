defmodule Homelab.Repo.Migrations.AddInternalDnsOnlyToDeployments do
  use Ecto.Migration

  def change do
    alter table(:deployments) do
      add :internal_dns_only, :boolean, null: false, default: false
    end
  end
end
