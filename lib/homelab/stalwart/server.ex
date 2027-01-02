defmodule Homelab.Stalwart.Server do
  @moduledoc """
  The mail server HIAB installed: which app it is, the domain it takes mail for, and what is
  known of its certificate. There is one or none, because the mail ports of the host can be
  published once.

    * `inbox` - the name of the account HIAB made to take the mail that has no account of its
      own
    * `set_up_at` - when its volumes were set up, or nil when they were not. They are cleared
      only while this is nil, and the app is deployed only while it is not.
    * `certificate_name` - the hostname in the certificate it was given last, or nil
    * `certificate_error` - why it did not get the certificate it should have, or nil
    * `exemption_error` - why the address the apps share may be blocked, or nil. See
      `Homelab.Stalwart.Exemptions`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Homelab.Repo
  alias Homelab.Stalwart.Password

  @type t :: %__MODULE__{}

  @admin "admin"
  @api_key "API key"

  schema "mail_servers" do
    field :singleton, :boolean, default: true
    field :domain, :string
    field :inbox, :string
    field :set_up_at, :utc_datetime
    field :certificate_name, :string
    field :certificate_expires_at, :utc_datetime
    field :certificate_error, :string
    field :exemption_error, :string

    belongs_to :deployment, Homelab.Deployments.Deployment

    timestamps(type: :utc_datetime)
  end

  def changeset(server, attrs) do
    server
    |> cast(attrs, [:domain, :inbox])
    |> validate_required([:deployment_id, :domain, :inbox])
    |> unique_constraint(:singleton, message: "there is already a mail server")
  end

  def certificate_changeset(server, attrs),
    do: cast(server, attrs, [:certificate_name, :certificate_expires_at, :certificate_error])

  @doc """
  Stores that its volumes are set up, and the key HIAB signs in to it with. It has no
  certificate then: the volume of that one is cleared with the others.
  """
  @spec set_up!(t(), String.t()) :: :ok
  def set_up!(%__MODULE__{} = server, key) do
    {:ok, _} =
      Repo.transact(fn ->
        :ok = Password.put!(server.deployment_id, @api_key, key)

        store(server,
          set_up_at: DateTime.utc_now(:second),
          certificate_name: nil,
          certificate_expires_at: nil,
          certificate_error: nil
        )
      end)

    :ok
  end

  @doc "Stores that its volumes are not set up any more. The next release sets them up."
  @spec forget_set_up!(t()) :: :ok
  def forget_set_up!(%__MODULE__{} = server) do
    {:ok, _} = store(server, set_up_at: nil)
    :ok
  end

  # Whatever `server` was read with.
  defp store(server, fields) do
    fields
    |> Enum.reduce(change(server), fn {field, value}, set -> force_change(set, field, value) end)
    |> Repo.update()
  end

  @doc """
  How HIAB signs in to it: with a key of its own, because the administrator can change their
  password in the web admin.
  """
  @spec login(t()) :: {:ok, {:api_key, String.t()}} | {:error, term()}
  def login(%__MODULE__{deployment_id: id}) do
    with {:ok, key} <- Password.fetch(id, @api_key), do: {:ok, {:api_key, key}}
  end

  @doc "The name of the account that administers it."
  @spec admin() :: String.t()
  def admin, do: @admin

  @doc "The full address of an account."
  @spec address(t(), String.t()) :: String.t()
  def address(%__MODULE__{domain: domain}, account), do: "#{account}@#{domain}"
end
