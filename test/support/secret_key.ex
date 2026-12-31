defmodule Homelab.TestSecretKey do
  @moduledoc """
  Runs part of a test under another `secret_key_base`, which is where `Homelab.Crypto`
  takes its key from. It is application-wide, so a test that uses this is not async.
  """

  alias Homelab.Crypto.KeyCheck
  alias Homelab.Repo

  @doc """
  Deletes the canary that the application wrote when `mix test` started it, so the test's
  database is one that no boot has checked.
  """
  def forget_canary do
    Repo.query!("DELETE FROM system_settings WHERE key = $1", [KeyCheck.canary_key()])
    :ok
  end

  @doc "The `secret_key_base` in force."
  def current, do: Application.fetch_env!(:homelab, HomelabWeb.Endpoint)[:secret_key_base]

  @doc "Calls `fun` with `key` as the `secret_key_base`, and puts the previous one back."
  def with_key(key, fun) do
    previous = current()
    put(key)

    try do
      fun.()
    after
      put(previous)
    end
  end

  defp put(key) do
    config = Application.fetch_env!(:homelab, HomelabWeb.Endpoint)
    Application.put_env(:homelab, HomelabWeb.Endpoint, Keyword.put(config, :secret_key_base, key))
  end
end
