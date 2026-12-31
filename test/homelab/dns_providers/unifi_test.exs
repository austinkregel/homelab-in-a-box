defmodule Homelab.DnsProviders.UnifiTest do
  use Homelab.DataCase, async: false

  alias Homelab.DnsProviders.Unifi
  alias Homelab.Networking.DnsZone
  alias Homelab.TestFixtures.ApiServer

  # Cloudflare's id for the zone. UniFi has no zones, and only the name is of use to it.
  @zone %DnsZone{name: "local", provider_zone_id: "zone_123"}

  setup do
    bypass = Bypass.open()
    base_url = ApiServer.unifi(bypass)

    Homelab.Settings.init_cache()
    Homelab.Settings.set("unifi_host", base_url)
    Homelab.Settings.set("unifi_api_key", "test-api-key")
    Homelab.Settings.set("unifi_site", "default")
    Homelab.Settings.set("unifi_api_version", "new")

    {:ok, bypass: bypass}
  end

  describe "driver metadata" do
    test "returns driver_id" do
      assert Unifi.driver_id() == "unifi"
    end

    test "returns display_name" do
      assert is_binary(Unifi.display_name())
    end

    test "returns description" do
      assert is_binary(Unifi.description())
    end

    test "returns scope as internal" do
      assert Unifi.scope() == :internal
    end
  end

  describe "list_records/1" do
    test "returns the records under the zone's name" do
      assert {:ok, [record]} = Unifi.list_records(@zone)
      assert %{id: "rec_1", name: "app.local", type: "A", value: "192.168.1.10"} = record
      assert Unifi.list_records(%DnsZone{name: "example.com"}) == {:ok, []}
    end

    test "returns error when not configured" do
      Homelab.Settings.delete("unifi_host")
      assert {:error, :not_configured} = Unifi.list_records(@zone)
    end

    test "returns error when api_key missing" do
      Homelab.Settings.delete("unifi_api_key")
      assert {:error, :not_configured} = Unifi.list_records(@zone)
    end
  end

  describe "create_record/2" do
    test "names the record under the zone, whichever way it was given" do
      for {name, fqdn} <- [
            {"new", "new.local"},
            {"new.local", "new.local"},
            {"local", "local"},
            {"@", "local"}
          ] do
        record = %{type: "A", name: name, value: "10.0.0.1"}
        assert {:ok, %{name: ^fqdn}} = Unifi.create_record(@zone, record)
      end
    end

    test "creates a CNAME record" do
      record = %{type: "CNAME", name: "alias", value: "target.local"}
      assert {:ok, %{type: "CNAME", value: "target.local"}} = Unifi.create_record(@zone, record)
    end

    test "creates a record with TTL" do
      record = %{type: "A", name: "ttl", value: "10.0.0.1", ttl: 600}
      assert {:ok, %{ttl: 600}} = Unifi.create_record(@zone, record)
    end
  end

  describe "update_record/3" do
    test "updates a record" do
      assert {:ok, _} = Unifi.update_record(@zone, "rec_1", %{value: "10.0.0.99"})
    end
  end

  describe "delete_record/2" do
    test "deletes a record by id" do
      assert :ok = Unifi.delete_record(@zone, "rec_1")
    end
  end

  describe "legacy API mode" do
    setup do
      Homelab.Settings.set("unifi_api_version", "legacy")
      :ok
    end

    test "list_records works in legacy mode" do
      assert {:ok, [%{id: "rec_1", name: "app.local"}]} = Unifi.list_records(@zone)
    end

    test "create_record works in legacy mode" do
      record = %{type: "A", name: "@", value: "10.0.0.1"}
      assert {:ok, %{name: "local"}} = Unifi.create_record(@zone, record)
    end

    test "delete_record works in legacy mode" do
      assert :ok = Unifi.delete_record(@zone, "rec_1")
    end
  end
end
