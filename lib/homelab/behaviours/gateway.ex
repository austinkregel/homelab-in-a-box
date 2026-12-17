defmodule Homelab.Behaviours.Gateway do
  @moduledoc """
  Behaviour for reverse proxy / gateway management.

  Implementations report a domain's TLS certificate state for a gateway like Traefik,
  Caddy, etc.
  """

  @callback driver_id() :: String.t()
  @callback display_name() :: String.t()
  @callback description() :: String.t()

  @callback provision_tls(domain :: String.t()) :: {:ok, map()} | {:error, term()}
  @callback check_tls_expiry(domain :: String.t()) :: {:ok, DateTime.t()} | {:error, term()}
end
