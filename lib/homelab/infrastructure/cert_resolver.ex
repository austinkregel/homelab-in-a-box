defmodule Homelab.Infrastructure.CertResolver do
  @moduledoc """
  Which Traefik routers HIAB defines name the `letsencrypt` certificate resolver: every
  TLS router, or none.

  Traefik is given that resolver only while `Homelab.Infrastructure.acme_ready?/0` holds
  (`acme_cmd/1` there). A router naming a resolver Traefik does not have is still served,
  with whatever certificate its store picks, and Traefik logs "Router uses a nonexistent
  certificate resolver" for it on every configuration reload. So routers name it on that
  same decision. Every router HIAB defines with TLS goes through here: a deployment's
  labels (`Homelab.Deployments.SpecBuilder`), the registry's and its mirror's labels
  (`Homelab.Infrastructure.Registry`), and the plane's own router in the dynamic-config
  file `Homelab.Infrastructure.self_ingress_yaml/3` renders (`resolver/1`).

  Labels are fixed when a container is created. A container created while ACME was held
  back keeps routers that name no resolver after ACME becomes ready, until it is created
  again.
  """

  alias Homelab.Infrastructure

  @resolver "letsencrypt"

  @doc """
  `labels` with `tls.certresolver=letsencrypt` added to every TLS router when
  `Infrastructure.acme_ready?/0` holds, and unchanged when it does not.

  Asks only when `labels` hold a TLS router. `acme_ready?/0` looks the base domain up in
  public DNS, so a caller that must not wait on DNS, such as one holding a database
  transaction, asks first and passes the answer to `name_on_tls_routers/2`.
  """
  @spec name_on_tls_routers(map()) :: map()
  def name_on_tls_routers(labels) when is_map(labels) do
    case tls_routers(labels) do
      [] -> labels
      routers -> name(labels, routers, Infrastructure.acme_ready?())
    end
  end

  @doc """
  `labels` with `tls.certresolver=letsencrypt` added to every TLS router when
  `acme_ready?` is true, and unchanged when it is false. `acme_ready?` is an answer
  `Infrastructure.acme_ready?/0` gave.
  """
  @spec name_on_tls_routers(map(), boolean()) :: map()
  def name_on_tls_routers(labels, acme_ready?) when is_map(labels) and is_boolean(acme_ready?),
    do: name(labels, tls_routers(labels), acme_ready?)

  @doc """
  The resolver a TLS router names: `"letsencrypt"` when `acme_ready?` is true, `nil` when
  it is false. `acme_ready?` is an answer `Infrastructure.acme_ready?/0` gave.

  For a router defined outside labels, such as one in a dynamic-config file.
  """
  @spec resolver(boolean()) :: String.t() | nil
  def resolver(true), do: @resolver
  def resolver(false), do: nil

  defp name(labels, routers, acme_ready?) do
    case resolver(acme_ready?) do
      nil ->
        labels

      resolver ->
        Map.merge(
          labels,
          Map.new(routers, fn {kind, router} ->
            {"traefik.#{kind}.routers.#{router}.tls.certresolver", resolver}
          end)
        )
    end
  end

  defp tls_routers(labels) do
    for {key, "true"} <- labels,
        [_, kind, router] <- [Regex.run(~r/^traefik\.(http|tcp)\.routers\.([^.]+)\.tls$/, key)],
        do: {kind, router}
  end
end
