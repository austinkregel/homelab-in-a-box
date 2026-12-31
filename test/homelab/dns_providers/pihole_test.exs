defmodule Homelab.DnsProviders.PiholeTest do
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  alias Homelab.DnsProviders.Pihole
  alias Homelab.Networking.DnsZone
  alias Homelab.TestFixtures.ApiServer

  @zone %DnsZone{name: "local", provider_zone_id: "zone_123"}

  setup do
    bypass = Bypass.open()
    base_url = ApiServer.pihole(bypass)

    Homelab.Settings.init_cache()
    Homelab.Settings.set("pihole_url", base_url)
    Homelab.Settings.set("pihole_api_key", "test-api-key")

    {:ok, bypass: bypass}
  end

  # Every request fails the test from here on.
  defp allow_no_request(bypass),
    do:
      Bypass.stub(bypass, :any, :any, fn conn -> flunk("#{conn.method} #{conn.request_path}") end)

  describe "driver metadata" do
    test "returns driver_id" do
      assert Pihole.driver_id() == "pihole"
    end

    test "returns scope as internal" do
      assert Pihole.scope() == :internal
    end

    test "writes A and CNAME records" do
      assert Pihole.supported_types() == ["A", "CNAME"]
    end
  end

  describe "list_records/1" do
    test "merges the A and CNAME records under the zone's name" do
      assert {:ok, records} = Pihole.list_records(@zone)

      assert Enum.map(records, &{&1.id, &1.name, &1.value}) == [
               {"A:host.local", "host.local", "192.168.1.10"},
               {"CNAME:app.local", "app.local", "server.local"}
             ]

      assert Pihole.list_records(%DnsZone{name: "example.com"}) == {:ok, []}
    end

    test "is an error when either list is refused, not a shorter list", %{bypass: bypass} do
      Bypass.stub(bypass, "GET", "/api/dns/local/a", &Plug.Conn.resp(&1, 403, "no"))
      assert Pihole.list_records(@zone) == {:error, {:api_error, 403, "no"}}
    end

    test "returns error when not configured" do
      Homelab.Settings.delete("pihole_url")
      assert {:error, :not_configured} = Pihole.list_records(@zone)
    end
  end

  describe "create_record/2" do
    test "creates an A record" do
      record = %{type: "A", name: "new.local", value: "192.168.1.100"}
      assert {:ok, %{id: "A:new.local"}} = Pihole.create_record(@zone, record)
    end

    test "creates a CNAME record" do
      record = %{type: "CNAME", name: "alias.local", value: "target.local"}
      assert {:ok, %{id: "CNAME:alias.local"}} = Pihole.create_record(@zone, record)
    end

    test "refuses every other type without asking Pi-hole", %{bypass: bypass} do
      allow_no_request(bypass)

      for type <- ~w(AAAA MX TXT SRV NS) do
        record = %{type: type, name: "new.local", value: "mail.local"}
        refused = {:error, {:unsupported_record_type, type}}

        assert Pihole.create_record(@zone, record) == refused
        assert Pihole.update_record(@zone, "A:new.local", record) == refused
      end
    end
  end

  describe "delete_record/2" do
    test "deletes a record by name" do
      assert :ok = Pihole.delete_record(@zone, "A:old.local")
    end

    test "knows no id that it did not give out, and does not ask Pi-hole", %{bypass: bypass} do
      allow_no_request(bypass)

      for id <- ["MX:example.com", "5f0c9a1e-7a53-4a37-9a51-1f6f5c1f8f11"],
          do: assert(Pihole.delete_record(@zone, id) == {:error, :unknown_record_id})
    end
  end
end
