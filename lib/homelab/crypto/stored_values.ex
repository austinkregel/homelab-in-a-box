defmodule Homelab.Crypto.StoredValues do
  @moduledoc """
  Every value in the database that `Homelab.Crypto` encrypted, whichever table it is in.

  Read with SQL rather than through the schemas, because the key check and a re-key run on
  a database that has not been migrated to this version yet.
  """

  alias Homelab.Repo

  @type t :: %{table: String.t(), id: integer(), name: String.t(), value: String.t()}

  # Each table that holds encrypted values, with the query for them. `name` is what an
  # error calls the value.
  @queries [
    {"system_settings",
     """
     SELECT id, 'setting ' || key, value
     FROM system_settings WHERE encrypted ORDER BY id
     """},
    {"deployment_secrets",
     """
     SELECT s.id, s.key || ' of ' || t.name || ' (deployment ' || s.deployment_id || ')', s.value
     FROM deployment_secrets s
     JOIN deployments d ON d.id = s.deployment_id
     JOIN app_templates t ON t.id = d.app_template_id
     ORDER BY s.id
     """},
    {"deployment_env",
     """
     SELECT s.id, s.key || ' of ' || t.name || ' (deployment ' || s.deployment_id || ')', s.value
     FROM deployment_env s
     JOIN deployments d ON d.id = s.deployment_id
     JOIN app_templates t ON t.id = d.app_template_id
     ORDER BY s.id
     """},
    {"mail_passwords",
     """
     SELECT id, 'the password of ' || account || ' (deployment ' || deployment_id || ')', value
     FROM mail_passwords ORDER BY id
     """}
  ]

  @doc "All of them. A table that the database does not have has none."
  @spec all() :: [t()]
  def all do
    for {table, query} <- tables(), [id, name, value] <- Repo.query!(query).rows do
      %{table: table, id: id, name: name, value: value}
    end
  end

  @doc "Keeps every write out of these tables until the transaction it is called in ends."
  @spec lock!() :: :ok
  def lock! do
    for {table, _query} <- tables() do
      Repo.query!("LOCK TABLE #{table} IN SHARE ROW EXCLUSIVE MODE")
    end

    :ok
  end

  @doc "Stores `value`, already encrypted, in place of the one that `stored` was read as."
  @spec replace!(t(), String.t()) :: :ok
  def replace!(%{table: table, id: id}, value) do
    %{num_rows: 1} = Repo.query!("UPDATE #{table} SET value = $1 WHERE id = $2", [value, id])
    :ok
  end

  @doc "The SQL statements that delete all of them, for an operator whose key is gone."
  @spec delete_statements() :: [String.t()]
  def delete_statements do
    for {table, _query} <- tables() do
      case table do
        "system_settings" -> "DELETE FROM system_settings WHERE encrypted;"
        table -> "DELETE FROM #{table};"
      end
    end
  end

  defp tables, do: Enum.filter(@queries, fn {table, _query} -> table?(table) end)

  defp table?(name) do
    %{rows: [[found]]} = Repo.query!("SELECT to_regclass($1) IS NOT NULL", [name])
    found
  end
end
