defmodule Homelab.Crypto.KeyCheck do
  @moduledoc """
  Whether the `secret_key_base` in force is the one this database was encrypted with.

  A boot asks before it migrates or writes anything, because a value encrypted with the
  wrong key is lost to whoever puts the right one back. The answer comes from the canary,
  a setting that holds a known value encrypted with the key. A database without one is
  answered for by the values stored in it: only the key that encrypted a value opens it
  (GCM authenticates it), so one that opens is proof, and others that do not were lost to
  an earlier change of key.
  """

  alias Homelab.Crypto
  alias Homelab.Crypto.StoredValues
  alias Homelab.Repo
  alias Homelab.Settings.SystemSetting

  @canary_key "encryption_key_canary"
  @canary_value "homelab"

  @doc "The key of the setting that holds the canary."
  @spec canary_key() :: String.t()
  def canary_key, do: @canary_key

  @doc """
  Raises when there is no key, or when it is not the one the database was encrypted with.
  Writes nothing.
  """
  @spec verify!() :: :ok
  def verify! do
    Crypto.require_key!()
    if fits?(&Crypto.read/1), do: :ok, else: raise(wrong_key_message())
  end

  @doc "Whether `verify!/0` would pass with `secret_key_base` as the key."
  @spec passes?(String.t()) :: boolean()
  def passes?(secret_key_base), do: fits?(&Crypto.read(&1, secret_key_base))

  defp fits?(read) do
    stored = StoredValues.all()
    stored == [] or Enum.any?(evidence(stored), &match?({:ok, _}, read.(&1.value)))
  end

  @doc """
  Writes the canary when there is none. For a database that `verify!/0` has passed and
  that has a settings table.
  """
  @spec record!() :: :ok
  def record! do
    Repo.insert!(
      %SystemSetting{
        key: @canary_key,
        value: Crypto.encrypt(@canary_value),
        encrypted: true,
        category: "system"
      },
      on_conflict: :nothing,
      conflict_target: :key
    )

    :ok
  end

  defp evidence(stored) do
    case Enum.filter(stored, &(&1.name == "setting " <> @canary_key)) do
      [] -> stored
      [canary] -> [canary]
    end
  end

  defp wrong_key_message do
    """
    The secret_key_base this app was started with is not the one this database was \
    encrypted with, so none of its stored passwords and tokens can be read.

    Nothing was changed. The key comes from SECRET_KEY_BASE, or from the secret_key_base \
    file in the homelab-iab-secrets volume when that is unset. Either the variable was \
    changed or the volume was replaced. Put the old key back and start the app again.

    If the change was meant and you have the old key, move the database to the new one:

        docker compose -f docker-compose.prod.yml run --rm homelab \\
          eval 'Homelab.Crypto.Rekey.run("<old secret_key_base>")'

    Only if the old key is gone for good: nobody can read what it encrypted. These \
    statements in HIAB's database delete all of it, so that the app starts and you can \
    enter it again. Read "If the old key is gone" in docs/operations.md first, because \
    running apps still have their values:

    #{Enum.map_join(StoredValues.delete_statements(), "\n", &("    " <> &1))}
    """
  end
end
