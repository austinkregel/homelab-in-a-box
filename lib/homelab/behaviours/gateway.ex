defmodule Homelab.Behaviours.Gateway do
  @moduledoc """
  Behaviour for reverse proxy / gateway management: the reverse proxy, such as Traefik or
  Caddy, that routes to deployments and terminates their TLS.
  """

  @callback driver_id() :: String.t()
  @callback display_name() :: String.t()
  @callback description() :: String.t()
end
