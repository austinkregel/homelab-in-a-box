defmodule Homelab.Stalwart.Server do
  @moduledoc """
  The mail server HIAB installed: which app it is, the domain it takes mail for, and what is
  known of its certificate. There is one or none, because the mail ports of the host can be
  published once.

  `inbox` is the name of the account HIAB made to take the mail that has no account of its
  own. `certificate_error` is why the last look for a renewed certificate failed, or nil.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @admin "admin"

  schema "mail_servers" do
    field :singleton, :boolean, default: true
    field :domain, :string
    field :inbox, :string
    field :certificate_expires_at, :utc_datetime
    field :certificate_error, :string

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
    do: cast(server, attrs, [:certificate_expires_at, :certificate_error])

  @doc "The name of the account that administers it."
  @spec admin() :: String.t()
  def admin, do: @admin

  @doc "The full address of an account."
  @spec address(t(), String.t()) :: String.t()
  def address(%__MODULE__{domain: domain}, account), do: "#{account}@#{domain}"
end
