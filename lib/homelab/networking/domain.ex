defmodule Homelab.Networking.Domain do
  use Ecto.Schema
  import Ecto.Changeset

  schema "domains" do
    field :fqdn, :string

    field :exposure_mode, Ecto.Enum,
      values: [:private, :sso_protected, :public],
      default: :sso_protected

    field :tls_status, Ecto.Enum,
      values: [:pending, :active, :expired, :failed],
      default: :pending

    field :tls_expires_at, :utc_datetime

    # What the domain is ACTUALLY serving, from a TLS handshake. `tls_status` and
    # `tls_expires_at` above are decided from the same handshake and written with it
    # (`Homelab.Networking.TlsObserver`); the status adds what the domain served before,
    # so a domain serving Traefik's default certificate is `:pending` if it never served
    # a valid one and `:failed` if it did.
    #
    # `nil` means never observed, which is a third thing from any status here.
    field :tls_observed_status, Ecto.Enum,
      values: [:valid, :expiring, :expired, :self_signed, :name_mismatch, :unreachable]

    field :tls_matched_name, :string
    field :tls_issuer, :string
    # When the handshake started, to the microsecond: `TlsObserver` orders two checks of
    # one domain by it.
    field :tls_checked_at, :utc_datetime_usec

    belongs_to :deployment, Homelab.Deployments.Deployment
    belongs_to :dns_zone, Homelab.Networking.DnsZone

    timestamps()
  end

  @required_fields ~w(fqdn deployment_id)a
  @optional_fields ~w(exposure_mode tls_status tls_expires_at dns_zone_id)a

  def changeset(domain, attrs) do
    domain
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_format(:fqdn, ~r/^[a-z0-9][a-z0-9.-]+[a-z0-9]$/,
      message: "must be a valid fully qualified domain name"
    )
    |> foreign_key_constraint(:deployment_id)
    |> unique_constraint(:fqdn)
  end

  @observation_fields ~w(tls_observed_status tls_matched_name tls_issuer tls_checked_at
                         tls_status tls_expires_at)a

  @doc """
  Records what a TLS handshake found, together with the `tls_status` and
  `tls_expires_at` decided from it, so the reading and the status on a row are always
  from the same handshake.
  Separate from `changeset/2` because it is written by `Homelab.Networking.TlsObserver`
  and never by a form: nothing an operator submits should be able to claim a
  certificate was seen.
  """
  def observation_changeset(domain, attrs) do
    domain
    |> cast(attrs, @observation_fields)
    |> validate_required([:tls_observed_status, :tls_checked_at, :tls_status])
  end
end
