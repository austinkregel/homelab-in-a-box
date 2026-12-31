defmodule Homelab.Repo.Migrations.ClearPlaintextEnvFromDisk do
  @moduledoc """
  Writes the tables that had readable environment values again, without them.

  Postgres leaves the contents of a dropped column and of an updated row in the table's
  file. `VACUUM FULL` copies what is still there to a new file and deletes the old one.
  """
  use Ecto.Migration

  # VACUUM cannot run in a transaction.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    for table <- ~w(deployments app_templates release_steps),
        do: repo().query!("VACUUM FULL #{table}", [], timeout: :infinity)
  end

  def down, do: :ok
end
