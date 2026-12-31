defmodule Homelab.Networking.DnsRecordTest do
  use Homelab.DataCase, async: true

  alias Homelab.Networking
  alias Homelab.Networking.DnsRecord
  import Homelab.Factory

  describe "list_dns_records_for_zone/1" do
    test "returns records for a specific zone" do
      zone = insert(:dns_zone)
      other_zone = insert(:dns_zone)
      insert(:dns_record, dns_zone: zone, name: "www")
      insert(:dns_record, dns_zone: other_zone, name: "mail")

      records = Networking.list_dns_records_for_zone(zone.id)
      assert length(records) == 1
      assert hd(records).name == "www"
    end

    test "orders by type then name" do
      zone = insert(:dns_zone)
      insert(:dns_record, dns_zone: zone, name: "bravo", type: "A")
      insert(:dns_record, dns_zone: zone, name: "alpha", type: "A")

      insert(:dns_record,
        dns_zone: zone,
        name: "cname",
        type: "CNAME",
        value: "alpha.example.com"
      )

      records = Networking.list_dns_records_for_zone(zone.id)
      types = Enum.map(records, & &1.type)
      assert types == ["A", "A", "CNAME"]
    end
  end

  describe "list_dns_records_for_deployment/1" do
    test "returns records for a specific deployment" do
      deployment = insert(:deployment)
      zone = insert(:dns_zone)
      insert(:dns_record, dns_zone: zone, deployment: deployment, name: "app")
      insert(:dns_record, dns_zone: zone, name: "other")

      records = Networking.list_dns_records_for_deployment(deployment.id)
      assert length(records) == 1
      assert hd(records).name == "app"
    end
  end

  describe "create_dns_record/1" do
    test "creates a record with valid attrs" do
      zone = insert(:dns_zone)

      attrs = %{
        dns_zone_id: zone.id,
        name: "www",
        type: "A",
        value: "10.0.0.1",
        ttl: 600,
        scope: :internal
      }

      assert {:ok, record} = Networking.create_dns_record(attrs)
      assert record.name == "www"
      assert record.type == "A"
      assert record.value == "10.0.0.1"
      assert record.scope == :internal
      assert record.managed == true
    end

    test "returns error with invalid type" do
      zone = insert(:dns_zone)
      attrs = %{dns_zone_id: zone.id, name: "www", type: "INVALID", value: "1.2.3.4"}
      assert {:error, changeset} = Networking.create_dns_record(attrs)
      assert errors_on(changeset).type != []
    end

    test "returns error with missing required fields" do
      assert {:error, changeset} = Networking.create_dns_record(%{})
      assert errors_on(changeset).name != []
      assert errors_on(changeset).type != []
      assert errors_on(changeset).value != []
    end
  end

  describe "MX and SRV fields" do
    defp errors(attrs) do
      defaults = %{dns_zone_id: 1, name: "@", type: "MX", value: "mail.example.com", priority: 10}
      errors_on(DnsRecord.changeset(%DnsRecord{}, Map.merge(defaults, attrs)))
    end

    defp srv(attrs \\ %{}) do
      Map.merge(
        %{type: "SRV", name: "_imaps._tcp", priority: 0, weight: 1, port: 993},
        attrs
      )
    end

    test "an MX record has a priority, and 0 is one" do
      assert errors(%{}) == %{}
      assert errors(%{priority: 0}) == %{}
      assert %{priority: ["can't be blank"]} = errors(%{priority: nil})
    end

    test "an MX record has no weight or port" do
      assert %{weight: ["does not apply to MX records"]} = errors(%{weight: 1})
      assert %{port: ["does not apply to MX records"]} = errors(%{port: 25})
    end

    test "an SRV record has a priority, a weight and a port, each a 16-bit number" do
      assert errors(srv()) == %{}

      for field <- [:priority, :weight, :port] do
        assert %{^field => ["can't be blank"]} = errors(srv(%{field => nil}))
        assert %{^field => [_]} = errors(srv(%{field => 65_536}))
        assert %{^field => [_]} = errors(srv(%{field => -1}))
        assert errors(srv(%{field => 65_535})) == %{}
      end
    end

    test "an SRV record's name starts with a service and a protocol" do
      assert errors(srv(%{name: "_imaps._tcp.mail.lab"})) == %{}
      assert errors(srv(%{name: "_Imaps._TCP"})) == %{}

      for name <- ["@", "imaps._tcp", "_imaps", "_imaps._http", "_imaps.tcp"],
          do: assert(%{name: [_]} = errors(srv(%{name: name})))
    end

    test "no other type has any of them" do
      a = %{type: "A", value: "10.0.0.1", priority: nil}
      assert errors(a) == %{}

      for field <- [:priority, :weight, :port],
          do:
            assert(%{^field => ["does not apply to A records"]} = errors(Map.put(a, field, 993)))
    end

    test "MX and SRV point at a host name, stored in lower case without the last dot" do
      for value <- ["10.0.0.1", "fe80::1", "https://mail.example.com", "mail.example.com:25"],
          type <- [%{}, srv()],
          do: assert(%{value: [_]} = errors(Map.put(type, :value, value)))

      changeset =
        DnsRecord.changeset(%DnsRecord{}, %{
          dns_zone_id: 1,
          name: "@",
          type: "MX",
          priority: 10,
          value: "Mail.Example.com."
        })

      assert get_field(changeset, :value) == "mail.example.com"
    end

    test "changing only the type checks the name and value that were there" do
      record = build(:dns_record, name: "www", type: "A", value: "10.0.0.1", dns_zone_id: 1)

      changeset =
        DnsRecord.changeset(record, %{type: "SRV", priority: 0, weight: 0, port: 1})

      assert %{name: [_], value: [_]} = errors_on(changeset)
    end

    test "a value too long for the column is an error on the field" do
      long = String.duplicate("a", 256)
      assert %{value: [_]} = errors(%{type: "TXT", priority: nil, value: long})
    end
  end

  describe "owner" do
    @attrs %{dns_zone_id: 1, name: "@", type: "MX", value: "mail.example.com", priority: 10}

    test "is not taken from params" do
      changeset = DnsRecord.changeset(%DnsRecord{}, Map.put(@attrs, :owner, "mail_domain:1"))
      assert get_field(changeset, :owner) == nil
    end

    test "is set by owned_changeset/3, and has 1 to 120 characters" do
      owned = &DnsRecord.owned_changeset(%DnsRecord{}, @attrs, &1)

      assert get_field(owned.("mail_domain:1"), :owner) == "mail_domain:1"
      assert %{owner: [_]} = errors_on(owned.(""))
      assert %{owner: [_]} = errors_on(owned.(String.duplicate("o", 121)))
    end

    test "two owners cannot hold the same record, and rows without an owner can repeat" do
      zone = insert(:dns_zone)
      attrs = %{@attrs | dns_zone_id: zone.id}

      assert {:ok, _} = Repo.insert(DnsRecord.owned_changeset(%DnsRecord{}, attrs, "a:1"))

      assert {:error, changeset} =
               Repo.insert(DnsRecord.owned_changeset(%DnsRecord{}, attrs, "b:1"))

      assert %{name: ["is already kept in step by another owner"]} = errors_on(changeset)

      other = %{attrs | priority: 20}
      assert {:ok, _} = Repo.insert(DnsRecord.owned_changeset(%DnsRecord{}, other, "b:1"))

      assert {:ok, _} = Networking.create_dns_record(attrs)
      assert {:ok, _} = Networking.create_dns_record(attrs)
    end
  end

  describe "update_dns_record/2" do
    test "updates record attributes" do
      record = insert(:dns_record)
      assert {:ok, updated} = Networking.update_dns_record(record, %{value: "10.0.0.2"})
      assert updated.value == "10.0.0.2"
    end
  end

  describe "delete_dns_record/1" do
    test "deletes a record" do
      record = insert(:dns_record)
      assert {:ok, _} = Networking.delete_dns_record(record)
      assert {:error, :not_found} = Networking.get_dns_record(record.id)
    end
  end
end
