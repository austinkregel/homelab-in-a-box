defmodule Homelab.Crypto do
  @moduledoc """
  Symmetric encryption for secrets stored at rest (system settings, per-deployment
  credentials, …).

  Uses AES-256-GCM with a random IV per message, keyed off the endpoint's
  `secret_key_base`. The encoded payload is `Base.encode64(iv <> tag <> ciphertext)`.
  """

  require Logger

  @doc "Encrypts `plaintext`, returning a Base64 `iv <> tag <> ciphertext` string."
  def encrypt(plaintext) when is_binary(plaintext) do
    secret = encryption_key()
    iv = :crypto.strong_rand_bytes(16)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, secret, iv, plaintext, "", true)

    Base.encode64(iv <> tag <> ciphertext)
  end

  @doc """
  The plaintext of a value produced by `encrypt/1`, or `:error` when the current key does
  not open it.
  """
  @spec read(String.t()) :: {:ok, String.t()} | :error
  def read(encoded) when is_binary(encoded), do: open(encoded, encryption_key())

  @doc "`read/1` with the key that `secret_key_base` gives instead of the current one."
  @spec read(String.t(), String.t()) :: {:ok, String.t()} | :error
  def read(encoded, secret_key_base) when is_binary(encoded) and is_binary(secret_key_base),
    do: open(encoded, derive(secret_key_base))

  @doc """
  Decrypts a value produced by `encrypt/1`, or returns `nil` if it cannot be
  decrypted with the current key.

  GCM verification fails — and `:crypto` returns the bare atom `:error` rather than
  raising — whenever `secret_key_base` is not the one the value was encrypted with,
  which happens if the persisted secret is lost (a recreated `homelab-iab-secrets`
  volume) or SECRET_KEY_BASE is set to something new. Returning that atom to callers
  is worse than useless: every caller here expects a binary, so `:error` would sail
  on to be JSON-encoded as the string "error" and used as a *password*, turning a
  key mismatch into an unexplainable 401 from a registry. Fail loudly, return nil.

  A value that is not even well-formed also returns nil rather than raising: a truncated
  row and one encrypted with another key are the same answer to every caller.
  """
  def decrypt(encoded) when is_binary(encoded) do
    case read(encoded) do
      {:ok, plaintext} ->
        plaintext

      :error ->
        Logger.error("""
        [Crypto] A stored secret could not be decrypted with the current \
        secret_key_base. It was encrypted with a different key, or damaged where it is \
        stored. If you have the key it was encrypted with, \
        Homelab.Crypto.Rekey.run/1 moves it to the current one. If not, enter it again.\
        """)

        nil
    end
  end

  @doc """
  Raises when there is no `secret_key_base` to encrypt with, or a blank one, which would
  encrypt with a key that anyone can work out.
  """
  @spec require_key!() :: :ok
  def require_key! do
    _ = encryption_key()
    :ok
  end

  defp open(encoded, key) do
    with {:ok, <<iv::binary-16, tag::binary-16, ciphertext::binary>>} <- Base.decode64(encoded),
         plaintext when is_binary(plaintext) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, "", tag, false) do
      {:ok, plaintext}
    else
      _ -> :error
    end
  end

  defp encryption_key do
    base = Application.get_env(:homelab, HomelabWeb.Endpoint)[:secret_key_base] || ""

    if String.trim(base) == "" do
      raise """
      secret_key_base is missing or blank, so stored secrets cannot be \
      encrypted or decrypted. Set SECRET_KEY_BASE (production) or ensure the \
      endpoint config provides :secret_key_base.\
      """
    end

    derive(base)
  end

  defp derive(secret_key_base), do: :crypto.hash(:sha256, secret_key_base)
end
