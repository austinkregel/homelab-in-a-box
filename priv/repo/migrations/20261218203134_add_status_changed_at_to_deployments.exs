defmodule Homelab.Repo.Migrations.AddStatusChangedAtToDeployments do
  use Ecto.Migration

  # When the row entered its current status, and the status it left then. The
  # reconciler's deploy timeout and its stranded-`:pending` grace window measure from
  # `status_changed_at`; the timeout leaves alone a `:deploying` row that came from
  # `:running`.
  #
  # An existing row's entry time was never recorded. `updated_at` is the latest write to
  # the row, so it is no earlier than the entry time: backfilled from it, a row can only
  # look younger than it is, never older, and no sweep fires early on its account. The
  # status it came from was never recorded either, and stays NULL; the deploy timeout
  # leaves a NULL row alone.
  def up do
    alter table(:deployments) do
      add :status_changed_at, :utc_datetime
      add :status_changed_from, :string
    end

    execute "UPDATE deployments SET status_changed_at = updated_at"

    # A row enters its first status when it is inserted, so an INSERT that does not name
    # the column (one written outside the schema) gets the insert time, in UTC like every
    # other timestamp here.
    alter table(:deployments) do
      modify :status_changed_at, :utc_datetime,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end
  end

  def down do
    alter table(:deployments) do
      remove :status_changed_at
      remove :status_changed_from
    end
  end
end
