defmodule Homelab.Stalwart.PreflightTest do
  @moduledoc "When an install of Stalwart is refused, and that nothing is made then."
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{AcmeStore, Deployments, FakeDns, MailDaemon, StackDaemon, Stalwart, Tenants}
  alias Homelab.Mocks.{DnsProvider, Orchestrator}

  @opts %{
    space: %{name: "Mail", slug: "mail"},
    host: "mail.example.test",
    domain: "example.test",
    inbox: "inbox"
  }

  setup do
    stub(Orchestrator, :list_volumes, fn -> {:ok, []} end)
    daemon = MailDaemon.start()
    %{daemon: daemon, dns: MailDaemon.ready_for_mail!("example.test")}
  end

  # The sentence of the refusal, once it is sure that nothing was made.
  defp refused(context, opts \\ %{}) do
    before = FakeDns.records(context.dns)
    assert {:error, reason} = @opts |> Map.merge(opts) |> Stalwart.install()

    assert Deployments.list_deployments() == []
    assert Tenants.list_tenants() == []
    assert FakeDns.records(context.dns) == before
    assert MailDaemon.containers(context.daemon) == []
    Stalwart.describe(reason)
  end

  test "nothing stands in the way", _context do
    assert {:ok, _} = Stalwart.install(@opts)
  end

  test "on Docker Swarm", context do
    StackDaemon.put_env(:orchestrator, Homelab.Orchestrators.DockerSwarm)
    assert refused(context) =~ "cannot be installed on Docker Swarm. Swarm passes connections on"
  end

  test "without an email for certificates, a DNS token, or a base domain that resolves",
       context do
    StackDaemon.put_env(:dns_readiness_check, false)
    assert refused(context) =~ "does not resolve"
    MailDaemon.setting("acme_dns_api_token", nil)
    assert refused(context) =~ "Traefik has no DNS token"
    MailDaemon.setting("acme_email", nil)
    assert refused(context) =~ "Save an email for them"
  end

  test "at an address under a wildcard, which it names", context do
    base = Homelab.Config.base_domain()
    assert refused(context, %{host: "mail.#{base}"}) =~ "wildcard certificate for *.#{base}"

    MailDaemon.setting("wildcard_domains", "example.test")
    assert refused(context) =~ "wildcard certificate for *.example.test"
    MailDaemon.setting("wildcard_domains", nil)

    # One a route has ordered by itself, which no setting knows of.
    MailDaemon.traefik_holds(context.daemon, [AcmeStore.certificate(["*.example.test"])])
    assert refused(context) =~ "wildcard certificate for *.example.test"
  end

  test "at an address that shares its certificate with other names", context do
    names = ["example.test", "mail.example.test"]
    MailDaemon.traefik_holds(context.daemon, [AcmeStore.certificate(names)])
    assert refused(context) =~ "a certificate that has other names in it"
  end

  test "without an internal DNS provider that can hold the records, or a zone", context do
    assert refused(context, %{domain: "example.net"}) == "HIAB has no DNS zone for example.net."

    stub(DnsProvider, :supported_types, fn -> ~w(A CNAME) end)
    assert refused(context) =~ "UniFi Network cannot hold MX and SRV records"

    StackDaemon.put_env(:internal_dns_provider, nil)
    assert refused(context) =~ "no DNS provider for your own network"
  end

  test "when the provider does not say what it has", context do
    stub(DnsProvider, :list_records, fn _ -> {:error, {:api_error, 401, "expired"}} end)
    assert refused(context) =~ "Its DNS records were not read."
  end

  test "for a domain that has mail records already, which it names and leaves", context do
    for record <- [
          %{type: "MX", name: "example.test", value: "mx.example.net", priority: 5},
          %{type: "SRV", name: "_imaps._tcp.example.test", value: "old.example.net", port: 993},
          %{type: "MX", name: "other.example.test", value: "mx.example.net", priority: 5}
        ],
        do: FakeDns.add(context.dns, record)

    message = refused(context)
    assert message =~ "UniFi Network already has records for mail at this domain"
    assert message =~ "MX example.test → mx.example.net"
    assert message =~ "SRV _imaps._tcp.example.test → old.example.net:993"
    refute message =~ "other.example.test"
  end

  test "when there is one" do
    assert {:ok, _} = Stalwart.install(@opts)
    space = insert(:tenant, slug: "other")

    assert Stalwart.install(%{@opts | space: space.id}) == {:error, :mail_server_exists}
    assert [_] = Deployments.list_deployments()
  end
end
