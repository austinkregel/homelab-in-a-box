defmodule Homelab.RefusedSettingWrites do
  @moduledoc """
  Makes the database refuse writes of the given settings for the rest of a test.

  A trigger raises the unique violation Postgres reports when a concurrent insert of the
  same key wins the race, so Ecto hands the write back as `{:error, changeset}` with
  "has already been taken" on the key, as it would in production. The trigger is created
  inside the test's sandbox transaction and goes with it.
  """

  alias Homelab.Repo

  @doc """
  Refuses every insert or update of a `system_settings` row whose key is in `keys`. With
  `value: value`, only a write of that stored value is refused.
  """
  @spec refuse!([String.t()], keyword()) :: :ok
  def refuse!(keys, opts \\ []) when is_list(keys) and keys != [] do
    name = "refuse_settings_#{System.unique_integer([:positive])}"

    condition =
      case Keyword.fetch(opts, :value) do
        {:ok, value} -> "NEW.key IN (#{literals(keys)}) AND NEW.value = #{literal(value)}"
        :error -> "NEW.key IN (#{literals(keys)})"
      end

    Repo.query!("""
    CREATE FUNCTION #{name}() RETURNS trigger AS $$
    BEGIN
      IF #{condition} THEN
        RAISE EXCEPTION USING ERRCODE = 'unique_violation',
          CONSTRAINT = 'system_settings_key_index',
          MESSAGE = 'duplicate key value violates unique constraint "system_settings_key_index"';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER #{name} BEFORE INSERT OR UPDATE ON system_settings
    FOR EACH ROW EXECUTE FUNCTION #{name}()
    """)

    :ok
  end

  defp literals(values), do: Enum.map_join(values, ", ", &literal/1)
  defp literal(value), do: "'" <> String.replace(value, "'", "''") <> "'"
end
