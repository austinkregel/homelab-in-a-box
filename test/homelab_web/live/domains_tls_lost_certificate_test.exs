defmodule HomelabWeb.DomainsTlsLostCertificateTest do
  @moduledoc """
  The Domains tab's TLS cell for a domain serving Traefik's default certificate says
  whether the domain ever served a valid one. `CertManager` records that in
  `tls_status`: `:failed` for a domain that served one and no longer does, `:pending`
  for one that never has.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    tenant = insert(:tenant)
    template = insert(:app_template)

    for {fqdn, lifecycle} <- [{"lost.example.com", :failed}, {"never.example.com", :pending}] do
      insert(:domain,
        fqdn: fqdn,
        deployment:
          insert(:deployment,
            tenant: tenant,
            app_template: template,
            status: :running,
            domain: fqdn
          ),
        tls_status: lifecycle,
        tls_observed_status: :self_signed,
        tls_issuer: "TRAEFIK DEFAULT CERT",
        tls_checked_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )
    end

    :ok
  end

  test "a domain that served a valid certificate is not reported as never issued", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

    assert has_element?(view, "#domain-lost-example-com [data-tls-status='self_signed']")

    assert has_element?(
             view,
             "#domain-lost-example-com",
             "Previously served a valid certificate"
           )

    refute has_element?(view, "#domain-lost-example-com", "ACME never issued")
  end

  test "a domain that never served one still says ACME never issued", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

    assert has_element?(view, "#domain-never-example-com", "ACME never issued")
    refute has_element?(view, "#domain-never-example-com", "Previously served")
  end
end
