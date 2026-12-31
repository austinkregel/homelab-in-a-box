defmodule Homelab.Repo.Migrations.AddUnguardedAtToDeployments do
  use Ecto.Migration

  def change do
    alter table(:deployments) do
      add :unguarded_at, :utc_datetime_usec
    end
  end
end
