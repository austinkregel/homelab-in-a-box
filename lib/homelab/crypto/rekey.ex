defmodule Homelab.Crypto.Rekey do
  @moduledoc """
  Moves everything encrypted in the database from an old `secret_key_base` to the current
  one.

  It runs in a node of its own, because the app does not start on a key the database was
  not encrypted with:

      bin/homelab eval 'Homelab.Crypto.Rekey.run("<old secret_key_base>")'

  and in the running app through `bin/homelab rpc`, for values that an earlier change of
  key left behind.
  """

  alias Homelab.Crypto
  alias Homelab.Crypto.KeyCheck
  alias Homelab.Crypto.StoredValues
  alias Homelab.Repo

  @doc """
  Re-encrypts, in one transaction, every stored value that `old_secret_key_base` opens, and
  leaves alone the ones the current key already opens. Prints and returns how many.

  Raises, with nothing changed, when neither key opens a value, naming each one.
  """
  @spec run(String.t()) :: {:ok, non_neg_integer()}
  def run(old_secret_key_base) when is_binary(old_secret_key_base) do
    if String.trim(old_secret_key_base) == "" do
      raise ArgumentError, "the old secret_key_base is blank"
    end

    Crypto.require_key!()

    {:ok, count} = with_repo(fn -> Repo.transaction(fn -> rekey(old_secret_key_base) end) end)

    IO.puts("Re-encrypted #{count} values with the current secret_key_base.")
    {:ok, count}
  end

  defp rekey(old_key) do
    StoredValues.lock!()

    {opened, unreadable} =
      StoredValues.all()
      |> Enum.reject(&match?({:ok, _}, Crypto.read(&1.value)))
      |> Enum.map(&{&1, Crypto.read(&1.value, old_key)})
      |> Enum.split_with(&match?({_stored, {:ok, _}}, &1))

    if unreadable != [], do: raise(unreadable_message(unreadable))

    Enum.each(opened, fn {stored, {:ok, plaintext}} ->
      StoredValues.replace!(stored, Crypto.encrypt(plaintext))
    end)

    KeyCheck.record!()

    length(opened)
  end

  defp unreadable_message(unreadable) do
    """
    Neither the old key given nor the current one opens these stored values:

    #{Enum.map_join(unreadable, "\n", fn {stored, _read} -> "  - #{stored.name}" end)}

    Nothing was changed. If that is all of them, the old key is not the right one. If it \
    is a few, they were lost to an earlier change of key: start the app with the old key, \
    enter or remove each of them, and run this again.
    """
  end

  # The running app has the repo started. A node started for this has nothing: it needs
  # what the app would use to reach its database, which can be a Postgres it runs itself.
  defp with_repo(fun) do
    if Process.whereis(Repo) do
      result = fun.()
      Homelab.Settings.warm_cache()
      result
    else
      {:ok, _started} = Application.ensure_all_started(:req)

      with {:error, reason} <- Homelab.Bootstrap.ensure_infrastructure() do
        raise "Could not reach the database: #{inspect(reason)}"
      end

      {:ok, result, _started} = Ecto.Migrator.with_repo(Repo, fn _repo -> fun.() end)
      result
    end
  end
end
