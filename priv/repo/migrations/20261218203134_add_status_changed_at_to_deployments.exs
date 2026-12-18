defmodule Homelab.Repo.Migrations.AddStatusChangedAtToDeployments do
  use Ecto.Migration

  # When the row entered its current status. The reconciler's deploy timeout and its
  # stranded-`:pending` grace window measure from this.
  #
  # An existing row's entry time was never recorded. `updated_at` is the latest write to
  # the row, so it is no earlier than the entry time: backfilled from it, a row can only
  # look younger than it is, never older, and no sweep fires early on its account.
  def up do
    alter table(:deployments) do
      add :status_changed_at, :utc_datetime
    end

    execute "UPDATE deployments SET status_changed_at = updated_at"

    alter table(:deployments) do
      modify :status_changed_at, :utc_datetime, null: false
    end
  end

  def down do
    alter table(:deployments) do
      remove :status_changed_at
    end
  end
end
