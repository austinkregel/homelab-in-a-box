defmodule Homelab.Gateways.Traefik do
  @moduledoc """
  Traefik reverse proxy / gateway implementation.

  Traefik's routes are the Docker labels `Homelab.Deployments.SpecBuilder` puts on each
  workload and the dynamic-config files `Homelab.Infrastructure` writes into Traefik's
  `/dynamic` volume. This module asks Traefik's API about a router's TLS.

  Configuration:
    config :homelab, Homelab.Gateways.Traefik,
      api_url: "http://traefik:8080"
  """

  @behaviour Homelab.Behaviours.Gateway

  @impl true
  def driver_id, do: "traefik"

  @impl true
  def display_name, do: "Traefik"

  @impl true
  def description, do: "Cloud-native reverse proxy with automatic HTTPS and Docker integration"

  @doc """
  Reads `domain`'s router back from Traefik's API.

  `cert_resolver` is the resolver Traefik reports the router naming, or `nil` when it
  names none. A router names none when its container was created while
  `Homelab.Infrastructure.acme_ready?/0` did not hold, and Traefik orders no certificate
  for it.
  """
  @impl true
  def provision_tls(domain) do
    config = config()
    api_url = Keyword.get(config, :api_url, "http://traefik:8080")

    # Traefik orders a router's certificate itself when the router names a resolver; this
    # reads the router back from its API.
    case Req.get("#{api_url}/api/http/routers/#{sanitize_router_name(domain)}", retry: false) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        tls_info = body["tls"] || %{}

        {:ok,
         %{
           domain: domain,
           cert_resolver: tls_info["certResolver"],
           status: :active
         }}

      {:ok, %Req.Response{status: 404}} ->
        {:error, :route_not_found}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  @impl true
  def check_tls_expiry(domain) do
    config = config()
    api_url = Keyword.get(config, :api_url, "http://traefik:8080")

    case Req.get("#{api_url}/api/http/routers/#{sanitize_router_name(domain)}", retry: false) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        case get_in(body, ["tls", "notAfter"]) do
          nil ->
            # Traefik doesn't always expose expiry via API, estimate 90 days from now
            {:ok, DateTime.add(DateTime.utc_now(), 90 * 24 * 3600, :second)}

          date_str ->
            case DateTime.from_iso8601(date_str) do
              {:ok, dt, _} -> {:ok, dt}
              _ -> {:error, :invalid_date}
            end
        end

      {:ok, %Req.Response{status: 404}} ->
        {:error, :route_not_found}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  # --- Helpers ---

  defp config do
    Application.get_env(:homelab, __MODULE__, [])
  end

  defp sanitize_router_name(domain) do
    domain
    |> String.replace(".", "-")
    |> String.replace(~r/[^a-z0-9-]/i, "")
    |> String.downcase()
  end
end
