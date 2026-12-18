defmodule Homelab.Repo.Migrations.AddRunningToSetAsideContainers do
  use Ecto.Migration

  # Null for a row written before this column: whether that container was running is
  # not known.
  def change do
    alter table(:set_aside_containers) do
      add :running, :boolean
    end
  end
end
