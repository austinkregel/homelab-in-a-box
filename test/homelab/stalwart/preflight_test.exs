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

  test "at an address that has a record already, which it names and leaves", context do
    for {type, value} <- [
          {"A", "192.0.2.9"},
          {"AAAA", "2001:db8::9"},
          {"CNAME", "nas.example.test"}
        ] do
      FakeDns.add(context.dns, %{type: type, name: "mail.example.test", value: value})
      FakeDns.add(context.dns, %{type: type, name: "nas.example.test", value: value})

      message = refused(context)
      assert message =~ "UniFi Network already has a record at mail.example.test"
      assert message =~ "#{type} mail.example.test → #{value}"
      refute message =~ "#{type} nas.example.test"
      FakeDns.drop(context.dns, type, "mail.example.test")
    end
  end

  test "at an address whose record was made by hand in HIAB, and not one of an app", context do
    zone = Homelab.Repo.get_by!(Homelab.Networking.DnsZone, name: "example.test")
    FakeDns.add(context.dns, %{type: "A", name: "mail.example.test", value: "192.0.2.9"})
    [%{id: id}] = FakeDns.records(context.dns)
    attrs = [name: "mail", type: "A", value: "192.0.2.9", dns_zone: zone, provider_record_id: id]

    record = insert(:dns_record, attrs)
    assert refused(context) =~ "A mail.example.test → 192.0.2.9"

    app = insert(:deployment, domain: "moved.example.test")
    record |> Ecto.Changeset.change(deployment_id: app.id) |> Homelab.Repo.update!()
    assert {:ok, _} = Stalwart.install(@opts)
  end

  test "when there is one" do
    assert {:ok, _} = Stalwart.install(@opts)
    space = insert(:tenant, slug: "other")

    assert Stalwart.install(%{@opts | space: space.id}) == {:error, :mail_server_exists}
    assert [_] = Deployments.list_deployments()
  end

  describe "another address" do
    setup do
      {:ok, %{release: release}} = Stalwart.install(@opts)
      app = Deployments.get_deployment!(release.deployment_id)
      assert Stalwart.Records.publish(Stalwart.server()) == :ok
      %{app: app}
    end

    defp move_refused(app, host) do
      assert {:error, changeset} = Deployments.update_deployment(app, %{"domain" => host})
      assert Deployments.get_deployment!(app.id).domain == "mail.example.test"
      Homelab.ChangesetErrors.to_sentence(changeset)
    end

    test "is saved when Stalwart could be installed there, with its own records in place", %{
      app: app
    } do
      assert {:ok, %{domain: "post.example.test"}} =
               Deployments.update_deployment(app, %{"domain" => "post.example.test"})
    end

    test "is refused under a wildcard, which it names", %{app: app} = context do
      MailDaemon.traefik_holds(context.daemon, [AcmeStore.certificate(["*.in.example.test"])])
      assert move_refused(app, "mail.in.example.test") =~ "certificate for *.in.example.test"
    end

    test "is refused where a record is that is not HIAB's, which it names",
         %{app: app} = context do
      FakeDns.add(context.dns, %{type: "A", name: "nas.example.test", value: "192.0.2.9"})
      assert move_refused(app, "nas.example.test") =~ "A nas.example.test → 192.0.2.9"
    end

    test "is refused while somebody else's mail records are there", %{app: app} = context do
      FakeDns.add(context.dns, %{type: "MX", name: "example.test", value: "mx.example.net"})
      assert move_refused(app, "post.example.test") =~ "MX example.test → mx.example.net"
    end

    test "cannot be none", %{app: app} do
      assert move_refused(app, "") =~ "Stalwart needs an address"
    end

    test "is not looked at when it stays, or for another app", %{app: app} = context do
      MailDaemon.setting("acme_email", nil)
      assert {:ok, _} = Deployments.update_deployment(app, %{domain: "mail.example.test"})

      FakeDns.add(context.dns, %{type: "A", name: "nas.example.test", value: "192.0.2.9"})
      other = insert(:deployment, domain: "web.example.test")
      assert {:ok, _} = Deployments.update_deployment(other, %{domain: "nas.example.test"})
    end
  end
end
