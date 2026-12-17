defmodule Homelab.Gateways.Traefik do
  @moduledoc """
  Traefik reverse proxy / gateway implementation.

  Traefik's routes are the Docker labels `Homelab.Deployments.SpecBuilder` puts on each
  workload and the dynamic-config files `Homelab.Infrastructure` writes into Traefik's
  `/dynamic` volume. Traefik orders and renews a router's certificate itself when the
  router names a resolver; `Homelab.Services.CertManager` reads what each domain is
  actually serving with a TLS handshake.
  """

  @behaviour Homelab.Behaviours.Gateway

  @impl true
  def driver_id, do: "traefik"

  @impl true
  def display_name, do: "Traefik"

  @impl true
  def description, do: "Cloud-native reverse proxy with automatic HTTPS and Docker integration"
end
