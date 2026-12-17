defmodule Homelab.Repo.Migrations.AddStopReasonToDeployments do
  use Ecto.Migration

  # Rows that are already stopped get no reason. A stop by the operator and a release
  # that rolled back a first deploy both left `status: stopped, external_id: nil`, so the
  # existing rows cannot be told apart, and an unset reason means "not stopped by the
  # operator", which is how every stack release treated them before this column.
  def change do
    alter table(:deployments) do
      add :stop_reason, :string
    end
  end
end
