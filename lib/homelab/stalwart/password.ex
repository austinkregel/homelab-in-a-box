defmodule Homelab.Stalwart.Password do
  @moduledoc """
  The password HIAB made for an account of the mail server, or the key it signs in with itself
  (`Homelab.Stalwart.Server.login/1`), under a name that no account can have. They are no
  variables of the app, so they are stored here, encrypted.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Homelab.{Crypto, Repo}
  alias Homelab.Deployments.StackRows

  schema "mail_passwords" do
    field :account, :string
    field :value, :string, redact: true

    belongs_to :deployment, Homelab.Deployments.Deployment

    timestamps(type: :utc_datetime)
  end

  @doc "Makes a password for `account`. Runs in the installer's transaction."
  @spec create!(integer(), String.t()) :: :ok
  def create!(deployment_id, account) do
    StackRows.insert!(%__MODULE__{
      deployment_id: deployment_id,
      account: account,
      value: Crypto.encrypt(generate())
    })

    :ok
  end

  @doc "Stores `value`, in place of the one `account` has."
  @spec put!(integer(), String.t(), String.t()) :: :ok
  def put!(deployment_id, account, value) do
    Repo.insert!(
      %__MODULE__{deployment_id: deployment_id, account: account, value: Crypto.encrypt(value)},
      on_conflict: {:replace, [:value, :updated_at]},
      conflict_target: [:deployment_id, :account]
    )

    :ok
  end

  @doc """
  A new password, of letters and digits only. Stalwart takes one that starts with `_` for the
  hash of another, and then refuses it at sign-in.
  """
  @spec generate() :: String.t()
  def generate, do: Base.encode32(:crypto.strong_rand_bytes(20), case: :lower)

  @doc "The password of `account`, decrypted."
  @spec fetch(integer(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def fetch(deployment_id, account) do
    value =
      Repo.one(
        from p in __MODULE__,
          where: p.deployment_id == ^deployment_id and p.account == ^account,
          select: p.value
      )

    case value && Crypto.decrypt(value) do
      nil -> {:error, {:mail_password_unreadable, account}}
      password -> {:ok, password}
    end
  end
end
