defmodule Homelab.Repo.Migrations.RecordConfirmedRecoveryKey do
  @moduledoc """
  Says which recovery key was confirmed as stored off this machine. The confirmation was a
  plain "true", so it is taken to be of the key that is there now.

  With no key there, or one that cannot be read, "true" stays. It is no key's fingerprint,
  so nothing counts as confirmed, and it still says that there was a key, so HIAB does not
  make another.
  """
  use Ecto.Migration

  alias Homelab.Backups.Keys

  @confirmed "FROM system_settings WHERE key = 'backup_recovery_key_escrowed' AND value = 'true'"

  def up do
    with %{rows: [_]} <- repo().query!("SELECT 1 " <> @confirmed),
         {:ok, key} <- Keys.read() do
      repo().query!(
        "UPDATE system_settings SET value = $1 WHERE id IN (SELECT id #{@confirmed})",
        [Keys.fingerprint_of(key)]
      )
    end
  end

  def down do
    repo().query!(
      "UPDATE system_settings SET value = 'true' WHERE key = 'backup_recovery_key_escrowed'"
    )
  end
end
