defmodule Homelab.NetworkingTest do
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox
  import Homelab.Factory

  alias Homelab.Networking
  alias Homelab.Networking.{Domain, DnsZone, DnsRecord}

  setup :set_mox_global
  setup :verify_on_exit!

  # Default: the provider has no pre-existing records, so push falls through to
  # create. Individual tests override with an explicit `expect(:list_records, ...)`
  # (expectations are consumed before stubs).
  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    :ok
  end

  # --- Domains ---

  describe "list_domains/0" do
    test "returns all domains with preloaded deployment" do
      deployment = insert(:deployment)
      insert(:domain, deployment: deployment)

      domains = Networking.list_domains()
      assert length(domains) == 1
      assert hd(domains).deployment != nil
    end

    test "returns empty list when no domains exist" do
      assert Networking.list_domains() == []
    end
  end

  describe "list_domains_for_deployment/1" do
    test "returns domains for a specific deployment" do
      deployment = insert(:deployment)
      other_deployment = insert(:deployment)
      insert(:domain, deployment: deployment)
      insert(:domain, deployment: other_deployment)

      domains = Networking.list_domains_for_deployment(deployment.id)
      assert length(domains) == 1
      assert hd(domains).deployment_id == deployment.id
    end

    test "returns empty list when deployment has no domains" do
      deployment = insert(:deployment)
      assert Networking.list_domains_for_deployment(deployment.id) == []
    end
  end

  describe "get_domain/1" do
    test "returns domain by id" do
      deployment = insert(:deployment)
      domain = insert(:domain, deployment: deployment)
      assert {:ok, found} = Networking.get_domain(domain.id)
      assert found.id == domain.id
      assert found.deployment != nil
    end

    test "returns error when not found" do
      assert {:error, :not_found} = Networking.get_domain(0)
    end
  end

  describe "get_domain_by_fqdn/1" do
    test "returns domain by fqdn" do
      deployment = insert(:deployment)
      insert(:domain, deployment: deployment, fqdn: "app.homelab.local")

      assert {:ok, found} = Networking.get_domain_by_fqdn("app.homelab.local")
      assert found.fqdn == "app.homelab.local"
    end

    test "returns error when fqdn not found" do
      assert {:error, :not_found} = Networking.get_domain_by_fqdn("nonexistent.homelab.local")
    end
  end

  describe "create_domain/1" do
    test "creates a domain with valid attrs" do
      deployment = insert(:deployment)

      attrs = %{
        fqdn: "nextcloud.friends.homelab.local",
        deployment_id: deployment.id,
        exposure_mode: :sso_protected
      }

      assert {:ok, %Domain{} = domain} = Networking.create_domain(attrs)
      assert domain.fqdn == "nextcloud.friends.homelab.local"
      assert domain.tls_status == :pending
      assert domain.exposure_mode == :sso_protected
    end

    test "returns error with invalid fqdn" do
      deployment = insert(:deployment)
      attrs = %{fqdn: "INVALID DOMAIN!", deployment_id: deployment.id}
      assert {:error, changeset} = Networking.create_domain(attrs)
      assert errors_on(changeset).fqdn != []
    end

    test "enforces unique fqdn constraint" do
      deployment = insert(:deployment)
      insert(:domain, deployment: deployment, fqdn: "taken.homelab.local")

      attrs = %{fqdn: "taken.homelab.local", deployment_id: deployment.id}
      assert {:error, changeset} = Networking.create_domain(attrs)
      assert errors_on(changeset).fqdn != []
    end

    test "returns error when missing required fields" do
      assert {:error, changeset} = Networking.create_domain(%{})
      assert errors_on(changeset).fqdn != []
      assert errors_on(changeset).deployment_id != []
    end
  end

  describe "update_domain/2" do
    test "updates domain attributes" do
      deployment = insert(:deployment)
      domain = insert(:domain, deployment: deployment)

      assert {:ok, updated} = Networking.update_domain(domain, %{tls_status: :active})
      assert updated.tls_status == :active
    end

    test "updates exposure_mode" do
      deployment = insert(:deployment)
      domain = insert(:domain, deployment: deployment, exposure_mode: :sso_protected)

      assert {:ok, updated} = Networking.update_domain(domain, %{exposure_mode: :public})
      assert updated.exposure_mode == :public
    end
  end

  describe "delete_domain/1" do
    test "deletes a domain" do
      deployment = insert(:deployment)
      domain = insert(:domain, deployment: deployment)
      assert {:ok, _} = Networking.delete_domain(domain)
      assert {:error, :not_found} = Networking.get_domain(domain.id)
    end
  end

  # --- DNS Zones ---

  describe "list_dns_zones/0" do
    test "returns all zones ordered by name" do
      insert(:dns_zone, name: "bravo.example.com")
      insert(:dns_zone, name: "alpha.example.com")

      zones = Networking.list_dns_zones()
      assert length(zones) == 2
      names = Enum.map(zones, & &1.name)
      assert names == ["alpha.example.com", "bravo.example.com"]
    end

    test "preloads dns_records" do
      zone = insert(:dns_zone)
      insert(:dns_record, dns_zone: zone)

      [loaded_zone] = Networking.list_dns_zones()
      assert length(loaded_zone.dns_records) == 1
    end

    test "returns empty list when no zones exist" do
      assert Networking.list_dns_zones() == []
    end
  end

  describe "get_dns_zone/1" do
    test "returns zone by id with dns_records preloaded" do
      zone = insert(:dns_zone)
      insert(:dns_record, dns_zone: zone)

      assert {:ok, found} = Networking.get_dns_zone(zone.id)
      assert found.id == zone.id
      assert length(found.dns_records) == 1
    end

    test "returns error when not found" do
      assert {:error, :not_found} = Networking.get_dns_zone(0)
    end
  end

  describe "get_dns_zone!/1" do
    test "returns zone by id" do
      zone = insert(:dns_zone)
      found = Networking.get_dns_zone!(zone.id)
      assert found.id == zone.id
    end

    test "raises when not found" do
      assert_raise Ecto.NoResultsError, fn ->
        Networking.get_dns_zone!(0)
      end
    end
  end

  describe "get_dns_zone_by_name/1" do
    test "returns zone by name" do
      insert(:dns_zone, name: "example.com")

      assert {:ok, found} = Networking.get_dns_zone_by_name("example.com")
      assert found.name == "example.com"
    end

    test "returns error when name not found" do
      assert {:error, :not_found} = Networking.get_dns_zone_by_name("nonexistent.com")
    end
  end

  describe "create_dns_zone/1" do
    test "creates a zone with valid attrs" do
      attrs = %{name: "myzone.example.com", provider: "cloudflare"}

      assert {:ok, %DnsZone{} = zone} = Networking.create_dns_zone(attrs)
      assert zone.name == "myzone.example.com"
      assert zone.provider == "cloudflare"
      assert zone.sync_status == :pending
    end

    test "creates a zone with default provider" do
      attrs = %{name: "manual.example.com"}
      assert {:ok, zone} = Networking.create_dns_zone(attrs)
      assert zone.provider == "manual"
    end

    test "returns error with invalid name" do
      attrs = %{name: "INVALID ZONE!"}
      assert {:error, changeset} = Networking.create_dns_zone(attrs)
      assert errors_on(changeset).name != []
    end

    test "enforces unique name constraint" do
      insert(:dns_zone, name: "unique.example.com")
      attrs = %{name: "unique.example.com"}
      assert {:error, changeset} = Networking.create_dns_zone(attrs)
      assert errors_on(changeset).name != []
    end

    test "returns error when name is missing" do
      assert {:error, changeset} = Networking.create_dns_zone(%{})
      assert errors_on(changeset).name != []
    end
  end

  describe "update_dns_zone/2" do
    test "updates zone attributes" do
      zone = insert(:dns_zone)

      assert {:ok, updated} =
               Networking.update_dns_zone(zone, %{
                 provider: "cloudflare",
                 sync_status: :synced
               })

      assert updated.provider == "cloudflare"
      assert updated.sync_status == :synced
    end
  end

  describe "delete_dns_zone/1" do
    test "deletes a zone" do
      zone = insert(:dns_zone)
      assert {:ok, _} = Networking.delete_dns_zone(zone)
      assert {:error, :not_found} = Networking.get_dns_zone(zone.id)
    end
  end

  # --- DNS Records ---

  describe "list_dns_records_for_zone/1" do
    test "returns records for a specific zone" do
      zone = insert(:dns_zone)
      other_zone = insert(:dns_zone)
      insert(:dns_record, dns_zone: zone, name: "www", type: "A")
      insert(:dns_record, dns_zone: other_zone, name: "mail", type: "A")

      records = Networking.list_dns_records_for_zone(zone.id)
      assert length(records) == 1
      assert hd(records).name == "www"
    end

    test "returns records ordered by type and name" do
      zone = insert(:dns_zone)
      insert(:dns_record, dns_zone: zone, name: "mail", type: "MX", value: "mail.example.com")
      insert(:dns_record, dns_zone: zone, name: "www", type: "A")
      insert(:dns_record, dns_zone: zone, name: "api", type: "A")

      records = Networking.list_dns_records_for_zone(zone.id)
      types_and_names = Enum.map(records, &{&1.type, &1.name})
      assert types_and_names == [{"A", "api"}, {"A", "www"}, {"MX", "mail"}]
    end

    test "returns empty list when zone has no records" do
      zone = insert(:dns_zone)
      assert Networking.list_dns_records_for_zone(zone.id) == []
    end
  end

  describe "list_dns_records_for_deployment/1" do
    test "returns records associated with a deployment" do
      deployment = insert(:deployment)
      zone = insert(:dns_zone)
      insert(:dns_record, dns_zone: zone, deployment: deployment, name: "app")

      records = Networking.list_dns_records_for_deployment(deployment.id)
      assert length(records) == 1
      assert hd(records).deployment_id == deployment.id
    end
  end

  describe "get_dns_record/1" do
    test "returns record by id with preloads" do
      zone = insert(:dns_zone)
      record = insert(:dns_record, dns_zone: zone)

      assert {:ok, found} = Networking.get_dns_record(record.id)
      assert found.id == record.id
      assert found.dns_zone != nil
    end

    test "returns error when not found" do
      assert {:error, :not_found} = Networking.get_dns_record(0)
    end
  end

  describe "get_dns_record!/1" do
    test "returns record by id" do
      zone = insert(:dns_zone)
      record = insert(:dns_record, dns_zone: zone)
      found = Networking.get_dns_record!(record.id)
      assert found.id == record.id
    end

    test "raises when not found" do
      assert_raise Ecto.NoResultsError, fn ->
        Networking.get_dns_record!(0)
      end
    end
  end

  describe "create_dns_record/1" do
    test "creates a record with valid attrs" do
      zone = insert(:dns_zone)

      attrs = %{
        name: "www",
        type: "A",
        value: "192.168.1.100",
        dns_zone_id: zone.id
      }

      assert {:ok, %DnsRecord{} = record} = Networking.create_dns_record(attrs)
      assert record.name == "www"
      assert record.type == "A"
      assert record.value == "192.168.1.100"
      assert record.ttl == 300
      assert record.managed == true
    end

    test "creates a CNAME record" do
      zone = insert(:dns_zone)

      attrs = %{
        name: "blog",
        type: "CNAME",
        value: "www.example.com",
        dns_zone_id: zone.id,
        ttl: 3600
      }

      assert {:ok, record} = Networking.create_dns_record(attrs)
      assert record.type == "CNAME"
      assert record.ttl == 3600
    end

    test "returns error with missing required fields" do
      assert {:error, changeset} = Networking.create_dns_record(%{})
      assert errors_on(changeset).name != []
      assert errors_on(changeset).type != []
      assert errors_on(changeset).value != []
      assert errors_on(changeset).dns_zone_id != []
    end

    test "validates record type" do
      zone = insert(:dns_zone)

      attrs = %{
        name: "test",
        type: "INVALID",
        value: "1.2.3.4",
        dns_zone_id: zone.id
      }

      assert {:error, changeset} = Networking.create_dns_record(attrs)
      assert errors_on(changeset).type != []
    end
  end

  describe "update_dns_record/2" do
    test "updates record value" do
      zone = insert(:dns_zone)
      record = insert(:dns_record, dns_zone: zone, value: "192.168.1.1")

      assert {:ok, updated} = Networking.update_dns_record(record, %{value: "10.0.0.1"})
      assert updated.value == "10.0.0.1"
    end
  end

  describe "delete_dns_record/1" do
    test "deletes a record" do
      zone = insert(:dns_zone)
      record = insert(:dns_record, dns_zone: zone)
      assert {:ok, _} = Networking.delete_dns_record(record)
      assert {:error, :not_found} = Networking.get_dns_record(record.id)
    end
  end

  # --- Sync / Push ---

  describe "sync_zones_from_registrar/0" do
    test "creates zones from registrar domains" do
      Homelab.Mocks.RegistrarProvider
      |> expect(:list_domains, fn ->
        {:ok,
         [
           %{
             name: "example.com",
             provider_zone_id: "zone_123",
             status: "active",
             name_servers: []
           },
           %{
             name: "example.org",
             provider_zone_id: "zone_456",
             status: "active",
             name_servers: []
           }
         ]}
      end)
      |> expect(:driver_id, fn -> "mock_registrar" end)
      |> expect(:driver_id, fn -> "mock_registrar" end)

      assert {:ok, results} = Networking.sync_zones_from_registrar()
      assert length(results) == 2

      zones = Networking.list_dns_zones()
      names = Enum.map(zones, & &1.name)
      assert "example.com" in names
      assert "example.org" in names
    end

    test "updates existing zones on re-sync" do
      insert(:dns_zone, name: "example.com", provider: "old_provider", sync_status: :pending)

      Homelab.Mocks.RegistrarProvider
      |> expect(:list_domains, fn ->
        {:ok,
         [
           %{
             name: "example.com",
             provider_zone_id: "zone_123",
             status: "active",
             name_servers: []
           }
         ]}
      end)
      |> expect(:driver_id, fn -> "mock_registrar" end)

      assert {:ok, _results} = Networking.sync_zones_from_registrar()

      assert {:ok, zone} = Networking.get_dns_zone_by_name("example.com")
      assert zone.provider == "mock_registrar"
      assert zone.sync_status == :synced
      assert zone.provider_zone_id == "zone_123"
    end

    test "returns error when registrar fails" do
      Homelab.Mocks.RegistrarProvider
      |> expect(:list_domains, fn -> {:error, :api_error} end)

      assert {:error, :api_error} = Networking.sync_zones_from_registrar()
    end
  end

  describe "ensure_deployment_dns_records/2" do
    test "creates DNS records for a deployment with public IP" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

      deployment = insert(:deployment, domain: "myapp.example.com")

      ip_config = %{public_ip: "203.0.113.1", internal_ip: nil}
      assert {:ok, results} = Networking.ensure_deployment_dns_records(deployment, ip_config)
      assert length(results) == 1

      assert {:ok, zone} = Networking.get_dns_zone_by_name("example.com")
      records = Networking.list_dns_records_for_zone(zone.id)
      assert length(records) == 1

      record = hd(records)
      assert record.name == "myapp"
      assert record.type == "A"
      assert record.value == "203.0.113.1"
      assert record.scope == :public
    end

    test "creates both public and internal records" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

      deployment = insert(:deployment, domain: "myapp.example.com")

      ip_config = %{public_ip: "203.0.113.1", internal_ip: "192.168.1.10"}
      assert {:ok, results} = Networking.ensure_deployment_dns_records(deployment, ip_config)
      assert length(results) == 2
    end

    test "returns empty list when deployment has no domain" do
      deployment = insert(:deployment, domain: nil)
      assert {:ok, []} = Networking.ensure_deployment_dns_records(deployment, %{})
    end

    test "returns empty list when domain is empty string" do
      deployment = insert(:deployment, domain: "")
      assert {:ok, []} = Networking.ensure_deployment_dns_records(deployment, %{})
    end

    test "creates records for additional_domains, not only the primary" do
      # A host alias used to be half a route: Traefik matched it and Let's Encrypt issued
      # for it, but nothing resolved the name. Reachable only for whoever had already
      # added the record by hand.
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

      deployment =
        insert(:deployment,
          domain: "communication.ventures",
          additional_domains: [
            %{"host" => "matrix.communication.ventures"},
            %{"host" => "ntfy.communication.ventures"}
          ]
        )

      assert {:ok, results} =
               Networking.ensure_deployment_dns_records(deployment, %{public_ip: "203.0.113.1"})

      assert length(results) == 3

      assert {:ok, zone} = Networking.get_dns_zone_by_name("communication.ventures")

      names =
        zone.id
        |> Networking.list_dns_records_for_zone()
        |> Enum.map(& &1.name)
        |> Enum.sort()

      assert names == ["@", "matrix", "ntfy"]
    end

    test "a path-scoped alias still gets its record" do
      # The path scopes which REQUESTS that host serves; the name still has to resolve.
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

      deployment =
        insert(:deployment,
          domain: "matrix.example.com",
          additional_domains: [
            %{"host" => "example.com", "path_prefix" => "/.well-known/matrix"}
          ]
        )

      assert {:ok, results} =
               Networking.ensure_deployment_dns_records(deployment, %{public_ip: "203.0.113.1"})

      assert length(results) == 2
    end

    test "an alias on a different apex lands in its own zone" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

      deployment =
        insert(:deployment,
          domain: "app.example.com",
          additional_domains: [%{"host" => "www.example.org"}]
        )

      assert {:ok, _} =
               Networking.ensure_deployment_dns_records(deployment, %{public_ip: "203.0.113.1"})

      assert {:ok, com} = Networking.get_dns_zone_by_name("example.com")
      assert {:ok, org} = Networking.get_dns_zone_by_name("example.org")

      assert [%{name: "app"}] = Networking.list_dns_records_for_zone(com.id)
      assert [%{name: "www"}] = Networking.list_dns_records_for_zone(org.id)
    end

    test "a host listed twice yields one record" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

      deployment =
        insert(:deployment,
          domain: "app.example.com",
          additional_domains: [%{"host" => "app.example.com"}]
        )

      assert {:ok, results} =
               Networking.ensure_deployment_dns_records(deployment, %{public_ip: "203.0.113.1"})

      assert length(results) == 1
    end

    # A partial write must not be reported in a way that loses the ids of what WAS
    # written. `PublishDns` can only undo records it was told about, so collapsing to a
    # bare {:error, _} left the primary's live record owned by nothing.
    #
    # The alias's zone fails because `x_y.com` cannot pass DnsZone's name format -- the
    # deployment is inserted around the changeset, as a row adopted or written before the
    # alias validation existed would be.
    test "a host whose zone fails does not cost the other hosts their records" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

      deployment =
        insert(:deployment,
          domain: "good.example.com",
          additional_domains: [%{"host" => "bad.x_y.com"}]
        )

      assert {:ok, results} =
               Networking.ensure_deployment_dns_records(deployment, %{public_ip: "203.0.113.1"})

      {written, failed} = Enum.split_with(results, &match?({:ok, _}, &1))

      assert length(written) == 1, "the primary's record should still have been written"
      assert length(failed) == 1, "the alias's zone failure should still be reported"

      assert [%{name: "good"}] = Networking.list_dns_records_for_deployment(deployment.id)
    end

    # `detect_ip_config/0` returns both addresses as nil whenever `host_ip/0` finds none
    # -- a loopback-only or IPv6-only host, one with neither a route nor a usable
    # interface. Nothing is asked for and nothing goes wrong, so this must stay the no-op
    # it has always been rather than failing the release with an EMPTY reason list.
    test "no address to publish is a no-op, not a failure" do
      deployment = insert(:deployment, domain: "app.example.com")

      assert {:ok, []} =
               Networking.ensure_deployment_dns_records(deployment, %{
                 public_ip: nil,
                 internal_ip: nil
               })

      assert {:ok, []} = Networking.ensure_deployment_dns_records(deployment, %{})
    end

    test "no address to publish is a no-op even when a host's zone is unusable" do
      # Nothing was requested, so there is nothing to fail over -- the bad zone is never
      # even reached.
      deployment =
        insert(:deployment,
          domain: "good.example.com",
          additional_domains: [%{"host" => "bad.x_y.com"}]
        )

      assert {:ok, []} = Networking.ensure_deployment_dns_records(deployment, %{})
    end

    test "reports one error per address a failed host would have written" do
      deployment = insert(:deployment, domain: "bad.x_y.com", additional_domains: [])

      # Nothing could be written at all, so there is nothing to lose -- this is the one
      # case that stays a top-level error.
      assert {:error, reasons} =
               Networking.ensure_deployment_dns_records(deployment, %{
                 public_ip: "203.0.113.1",
                 internal_ip: "192.168.1.10"
               })

      assert length(reasons) == 2
    end

    test "reuses existing zone if one matches the domain" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

      existing_zone = insert(:dns_zone, name: "example.com", provider: "cloudflare")
      deployment = insert(:deployment, domain: "sub.example.com")

      ip_config = %{public_ip: "1.2.3.4"}
      assert {:ok, _} = Networking.ensure_deployment_dns_records(deployment, ip_config)

      zones = Networking.list_dns_zones()
      assert length(zones) == 1
      assert hd(zones).id == existing_zone.id
    end
  end

  describe "ensure_system_dns_record/2" do
    test "creates a public A record not tied to any deployment" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

      assert {:ok, results} =
               Networking.ensure_system_dns_record("registry.example.com", %{
                 public_ip: "203.0.113.5"
               })

      assert length(results) == 1

      assert {:ok, zone} = Networking.get_dns_zone_by_name("example.com")
      [record] = Networking.list_dns_records_for_zone(zone.id)
      assert record.name == "registry"
      assert record.type == "A"
      assert record.value == "203.0.113.5"
      assert record.scope == :public
      assert record.deployment_id == nil
    end

    test "creates nothing when no IP is supplied" do
      assert {:ok, []} = Networking.ensure_system_dns_record("registry.example.com", %{})
    end
  end

  describe "cleanup_deployment_dns_records/1" do
    test "deletes managed records for a deployment" do
      deployment = insert(:deployment)
      zone = insert(:dns_zone)
      insert(:dns_record, dns_zone: zone, deployment: deployment, managed: true)
      insert(:dns_record, dns_zone: zone, deployment: deployment, managed: false)

      assert :ok = Networking.cleanup_deployment_dns_records(deployment.id)

      remaining = Networking.list_dns_records_for_deployment(deployment.id)
      assert length(remaining) == 1
      assert hd(remaining).managed == false
    end

    test "pushes deletions to provider for records with provider_record_id" do
      Homelab.Mocks.DnsProvider
      |> expect(:delete_record, fn _zone_ref, "prov_rec_1" -> :ok end)

      deployment = insert(:deployment)
      zone = insert(:dns_zone, provider_zone_id: "zone_abc")

      insert(:dns_record,
        dns_zone: zone,
        deployment: deployment,
        managed: true,
        scope: :public,
        provider_record_id: "prov_rec_1"
      )

      assert :ok = Networking.cleanup_deployment_dns_records(deployment.id)
    end

    # `push_record_deletion/1` sat inside an `Enum.each` that discarded its result, and
    # the local row was then deleted unconditionally. A provider that refuses the
    # deletion therefore left the record LIVE at Cloudflare with nothing locally that
    # remembers it existed — an orphan no cleanup can ever reach again — and the caller
    # was told `:ok`.
    #
    # Keeping the row is half the fix and the more important half: it is the only handle
    # a retry has on the provider record.
    test "a refused provider deletion fails, and keeps the local row" do
      Homelab.Mocks.DnsProvider
      |> expect(:delete_record, fn _zone_ref, "prov_rec_1" ->
        {:error, {:api_error, 500, "nope"}}
      end)

      deployment = insert(:deployment)
      zone = insert(:dns_zone, provider_zone_id: "zone_abc")

      record =
        insert(:dns_record,
          dns_zone: zone,
          deployment: deployment,
          managed: true,
          scope: :public,
          provider_record_id: "prov_rec_1"
        )

      log =
        capture_log(fn ->
          assert {:error, {:dns_deletion_failed, failures}} =
                   Networking.cleanup_deployment_dns_records(deployment.id)

          assert [{_id, _reason}] = failures
        end)

      assert log =~ "DNS provider refused deletion of #{record.name}/#{record.type}"

      assert [kept] = Networking.list_dns_records_for_deployment(deployment.id)
      assert kept.provider_record_id == "prov_rec_1"
    end
  end

  describe "push_record_to_provider/1" do
    test "creates a record when the provider has no matching one, storing its id" do
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn _zone_ref -> {:ok, []} end)
      |> expect(:create_record, fn _zone_ref, record_attrs ->
        assert record_attrs.name == "www"
        assert record_attrs.type == "A"
        {:ok, %{id: "provider_rec_42"}}
      end)

      zone = insert(:dns_zone, name: "example.com")
      record = insert(:dns_record, dns_zone: zone, name: "www", type: "A", scope: :public)

      Networking.push_record_to_provider(record)

      assert {:ok, updated} = Networking.get_dns_record(record.id)
      assert updated.provider_record_id == "provider_rec_42"
    end

    test "updates a pre-existing provider record instead of duplicating it" do
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn _zone_ref ->
        {:ok, [%{id: "existing_99", name: "www.example.com", type: "A", value: "1.1.1.1"}]}
      end)
      |> expect(:update_record, fn _zone_ref, "existing_99", _attrs ->
        {:ok, %{id: "existing_99"}}
      end)

      zone = insert(:dns_zone, name: "example.com")
      record = insert(:dns_record, dns_zone: zone, name: "www", type: "A", scope: :public)

      Networking.push_record_to_provider(record)

      assert {:ok, updated} = Networking.get_dns_record(record.id)
      assert updated.provider_record_id == "existing_99"
    end

    test "uses a stored provider_record_id directly without listing" do
      # No list_records expectation => it must not be called.
      Homelab.Mocks.DnsProvider
      |> expect(:update_record, fn _zone_ref, "stored_7", _attrs -> {:ok, %{id: "stored_7"}} end)

      zone = insert(:dns_zone, name: "example.com")

      record =
        insert(:dns_record,
          dns_zone: zone,
          name: "www",
          type: "A",
          scope: :public,
          provider_record_id: "stored_7"
        )

      Networking.push_record_to_provider(record)

      assert {:ok, updated} = Networking.get_dns_record(record.id)
      assert updated.provider_record_id == "stored_7"
    end

    # Creating without the list could write a second copy of a record that is there already.
    test "a list that cannot be read is a failure, and nothing is created" do
      # No create_record expectation => it must not be called.
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn _zone -> {:error, {:api_error, 503, "busy"}} end)

      zone = insert(:dns_zone, name: "example.com")
      record = insert(:dns_record, dns_zone: zone, name: "www", type: "A", scope: :public)

      assert {:error, message} = Networking.push_record_to_provider(record)
      assert message =~ "Mock DNS answered 503: busy"

      assert {:ok, updated} = Networking.get_dns_record(record.id)
      assert updated.provider_record_id == nil
      assert updated.last_sync_error == message
    end

    test "a record whose stored id is gone is created again when it is not in the list" do
      Homelab.Mocks.DnsProvider
      |> expect(:update_record, fn _zone, "stale_id", _attrs ->
        {:error, {:api_error, 404, "not found"}}
      end)
      |> expect(:list_records, fn _zone -> {:ok, []} end)
      |> expect(:create_record, fn _zone, _attrs -> {:ok, %{id: "fresh_id"}} end)

      record = insert(:dns_record, name: "www", provider_record_id: "stale_id")

      assert :ok = Networking.push_record_to_provider(record)
      assert {:ok, %{provider_record_id: "fresh_id"}} = Networking.get_dns_record(record.id)
    end

    # 400 is what an id gets that is not in the form the provider's ids take now.
    test "a record that is in the list under another id is updated there, not duplicated" do
      zone = insert(:dns_zone, name: "example.com")

      for status <- [400, 404] do
        Homelab.Mocks.DnsProvider
        |> expect(:update_record, fn _zone, "old_id", _attrs ->
          {:error, {:api_error, status, "no such record"}}
        end)
        |> expect(:list_records, fn _zone ->
          {:ok, [%{id: "new_id", name: "www.example.com", type: "A", value: "192.168.1.10"}]}
        end)
        |> expect(:update_record, fn _zone, "new_id", _attrs -> {:ok, %{id: "new_id"}} end)

        record =
          insert(:dns_record,
            dns_zone: zone,
            name: "www",
            scope: :internal,
            provider_record_id: "old_id"
          )

        assert :ok = Networking.push_record_to_provider(record)
        assert {:ok, %{provider_record_id: "new_id"}} = Networking.get_dns_record(record.id)
      end
    end

    test "a refused update of a record that is there under its id stays a refusal" do
      Homelab.Mocks.DnsProvider
      |> expect(:update_record, fn _zone, "id_1", _attrs ->
        {:error, {:api_error, 400, %{"message" => "invalid address"}}}
      end)
      |> expect(:list_records, fn _zone ->
        {:ok, [%{id: "id_1", name: "www.example.com", type: "A", value: "192.168.1.10"}]}
      end)

      zone = insert(:dns_zone, name: "example.com")
      record = insert(:dns_record, dns_zone: zone, name: "www", provider_record_id: "id_1")

      assert {:error, "Mock DNS answered 400: invalid address"} =
               Networking.push_record_to_provider(record)
    end

    test "a type the provider does not hold is refused before any request" do
      # No other expectation => no request may be made.
      Homelab.Mocks.DnsProvider
      |> stub(:supported_types, fn -> ~w(A CNAME) end)

      record = insert(:dns_record, type: "MX", value: "mail.example.com", priority: 10)

      assert {:error, "HIAB does not write MX records to Mock DNS"} =
               Networking.push_record_to_provider(record)
    end

    test "a driver gets the zone's row, and the record's priority, weight and port" do
      zone = insert(:dns_zone, name: "example.com", provider_zone_id: "cf_1")
      zone_id = zone.id

      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn %DnsZone{id: ^zone_id} -> {:ok, []} end)
      |> expect(:create_record, fn %DnsZone{id: ^zone_id, name: "example.com"}, attrs ->
        assert attrs == %{
                 name: "_imaps._tcp",
                 type: "SRV",
                 value: "mail.example.com",
                 ttl: 300,
                 priority: 0,
                 weight: 1,
                 port: 993
               }

        {:ok, %{id: "srv_1"}}
      end)

      record =
        insert(:dns_record,
          dns_zone: zone,
          name: "_imaps._tcp",
          type: "SRV",
          value: "mail.example.com",
          priority: 0,
          weight: 1,
          port: 993
        )

      assert :ok = Networking.push_record_to_provider(record)
    end

    # A name can hold several MX records; an A record takes over the one at its name.
    test "an MX record does not take over another MX at its name" do
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn _zone ->
        {:ok,
         [
           %{
             id: "other",
             name: "example.com",
             type: "MX",
             value: "other.example.com",
             priority: 10
           },
           %{
             id: "backup",
             name: "example.com",
             type: "MX",
             value: "mail.example.com",
             priority: 20
           }
         ]}
      end)
      |> expect(:create_record, fn _zone, _attrs -> {:ok, %{id: "mine"}} end)

      record =
        insert(:dns_record,
          dns_zone: insert(:dns_zone, name: "example.com"),
          name: "@",
          type: "MX",
          value: "mail.example.com",
          priority: 10
        )

      assert :ok = Networking.push_record_to_provider(record)
      assert {:ok, %{provider_record_id: "mine"}} = Networking.get_dns_record(record.id)
    end

    test "an MX record that is there already is updated" do
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn _zone ->
        {:ok,
         [
           %{
             id: "mx_1",
             name: "Example.com",
             type: "MX",
             value: "Mail.Example.com.",
             priority: 10
           }
         ]}
      end)
      |> expect(:update_record, fn _zone, "mx_1", _attrs -> {:ok, %{id: "mx_1"}} end)

      record =
        insert(:dns_record,
          dns_zone: insert(:dns_zone, name: "example.com"),
          name: "@",
          type: "MX",
          value: "mail.example.com",
          priority: 10
        )

      assert :ok = Networking.push_record_to_provider(record)
    end

    # An MX saved before HIAB kept a priority has none, and its row still has to say how
    # publishing it went.
    test "a long refusal is stored on a row that is no longer valid" do
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn _zone ->
        {:error, {:api_error, 500, %{"message" => String.duplicate("long ", 100)}}}
      end)

      record = insert(:dns_record, type: "MX", value: "mail.example.com", priority: nil)

      assert {:error, _} = Networking.push_record_to_provider(record)
      assert {:ok, %{last_sync_error: stored}} = Networking.get_dns_record(record.id)
      assert String.length(stored) == 255
    end

    test "handles provider error gracefully" do
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn _zone -> {:ok, []} end)
      |> expect(:create_record, fn _zone, _record -> {:error, :timeout} end)

      zone = insert(:dns_zone)
      record = insert(:dns_record, dns_zone: zone, scope: :public)

      Networking.push_record_to_provider(record)

      assert {:ok, unchanged} = Networking.get_dns_record(record.id)
      assert unchanged.provider_record_id == nil
    end
  end

  describe "change_domain/2" do
    test "returns a changeset" do
      deployment = insert(:deployment)
      domain = insert(:domain, deployment: deployment)
      changeset = Networking.change_domain(domain, %{tls_status: :active})
      assert %Ecto.Changeset{} = changeset
    end
  end

  describe "change_dns_zone/2" do
    test "returns a changeset" do
      zone = insert(:dns_zone)
      changeset = Networking.change_dns_zone(zone, %{provider: "new_provider"})
      assert %Ecto.Changeset{} = changeset
    end
  end

  describe "change_dns_record/2" do
    test "returns a changeset" do
      zone = insert(:dns_zone)
      record = insert(:dns_record, dns_zone: zone)
      changeset = Networking.change_dns_record(record, %{value: "10.0.0.1"})
      assert %Ecto.Changeset{} = changeset
    end
  end

  describe "sync_zones_from_registrar/0 no registrar" do
    test "returns error when no registrar is configured" do
      original = Application.get_env(:homelab, :registrar)
      Application.put_env(:homelab, :registrar, nil)

      on_exit(fn -> Application.put_env(:homelab, :registrar, original) end)

      assert {:error, :no_registrar_configured} = Networking.sync_zones_from_registrar()
    end
  end

  describe "push_record_to_provider/1 edge cases" do
    test "does not update provider_record_id when provider returns no id" do
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn _zone -> {:ok, []} end)
      |> expect(:create_record, fn _zone, _record -> {:ok, %{}} end)

      zone = insert(:dns_zone, name: "example.com")
      record = insert(:dns_record, dns_zone: zone, scope: :public)

      Networking.push_record_to_provider(record)

      assert {:ok, unchanged} = Networking.get_dns_record(record.id)
      assert unchanged.provider_record_id == nil
    end

    test "pushes record to internal DNS provider" do
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, fn _zone -> {:ok, []} end)
      |> expect(:create_record, fn _zone, record_attrs ->
        assert record_attrs.name == "internal-host"
        {:ok, %{id: "internal_rec_1"}}
      end)

      zone = insert(:dns_zone, name: "example.com")
      record = insert(:dns_record, dns_zone: zone, name: "internal-host", scope: :internal)

      Networking.push_record_to_provider(record)

      assert {:ok, updated} = Networking.get_dns_record(record.id)
      assert updated.provider_record_id == "internal_rec_1"
    end

    test "pushes record to both public and internal providers" do
      Homelab.Mocks.DnsProvider
      |> expect(:list_records, 2, fn _zone -> {:ok, []} end)
      |> expect(:create_record, 2, fn _zone, _record -> {:ok, %{id: "both_rec"}} end)

      zone = insert(:dns_zone, name: "example.com")
      record = insert(:dns_record, dns_zone: zone, scope: :both)

      Networking.push_record_to_provider(record)

      assert {:ok, updated} = Networking.get_dns_record(record.id)
      assert updated.provider_record_id == "both_rec"
    end
  end

  describe "ensure_deployment_dns_records/2 additional paths" do
    test "creates only internal record when public_ip is nil" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r_int"}} end)

      deployment = insert(:deployment, domain: "app.example.com")

      ip_config = %{public_ip: nil, internal_ip: "10.0.0.5"}
      assert {:ok, results} = Networking.ensure_deployment_dns_records(deployment, ip_config)
      assert length(results) == 1

      assert {:ok, zone} = Networking.get_dns_zone_by_name("example.com")
      records = Networking.list_dns_records_for_zone(zone.id)
      assert length(records) == 1
      assert hd(records).scope == :internal
      assert hd(records).value == "10.0.0.5"
    end

    test "updates existing DNS record on re-call (upsert)" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r_upsert"}} end)

      zone = insert(:dns_zone, name: "example.com")
      deployment = insert(:deployment, domain: "app.example.com")

      insert(:dns_record,
        dns_zone: zone,
        deployment: deployment,
        name: "app",
        type: "A",
        value: "1.1.1.1",
        scope: :public,
        managed: true
      )

      ip_config = %{public_ip: "2.2.2.2", internal_ip: nil}
      assert {:ok, _results} = Networking.ensure_deployment_dns_records(deployment, ip_config)

      records = Networking.list_dns_records_for_zone(zone.id)
      public_records = Enum.filter(records, &(&1.scope == :public))
      assert length(public_records) == 1
      assert hd(public_records).value == "2.2.2.2"
    end

    test "handles root domain (record name becomes @)" do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r_root"}} end)

      deployment = insert(:deployment, domain: "example.com")

      ip_config = %{public_ip: "5.5.5.5"}
      assert {:ok, results} = Networking.ensure_deployment_dns_records(deployment, ip_config)
      assert length(results) == 1

      assert {:ok, zone} = Networking.get_dns_zone_by_name("example.com")
      records = Networking.list_dns_records_for_zone(zone.id)
      assert hd(records).name == "@"
    end
  end

  describe "cleanup_deployment_dns_records/1 edge cases" do
    test "skips provider deletion when record has no provider_record_id" do
      deployment = insert(:deployment)
      zone = insert(:dns_zone)

      insert(:dns_record,
        dns_zone: zone,
        deployment: deployment,
        managed: true,
        provider_record_id: nil
      )

      assert :ok = Networking.cleanup_deployment_dns_records(deployment.id)
      assert Networking.list_dns_records_for_deployment(deployment.id) == []
    end
  end
end
