defmodule Homelab.DnsProviders.UnifiTest do
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.DnsProviders.Unifi
  alias Homelab.{Networking, Settings}
  alias Homelab.Networking.DnsZone
  alias Homelab.TestFixtures.UnifiServer

  # Cloudflare's id for the zone. UniFi has no zones, and only the name is of use to it.
  @zone %DnsZone{name: "example.com", provider_zone_id: "zone_123"}
  @policies "integration/v1/sites/#{UnifiServer.site_id()}/dns/policies"
  @static_dns "v2/api/site/default/static-dns"

  setup do
    {:ok, bypass: Bypass.open()}
  end

  defp record(attrs),
    do: Map.merge(%{type: "A", name: "nas", value: "192.0.2.10", ttl: 300}, Map.new(attrs))

  defp a_policy(id, name, address \\ "192.0.2.10") do
    UnifiServer.policy(id, "A_RECORD", %{
      "domain" => name,
      "ipv4Address" => address,
      "ttlSeconds" => 300
    })
  end

  defp resp(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, body)
  end

  describe "driver metadata" do
    test "names the driver and what it is for" do
      assert Unifi.driver_id() == "unifi"
      assert Unifi.display_name() == "UniFi Network"
      assert is_binary(Unifi.description())
      assert Unifi.scope() == :internal
    end
  end

  test "needs a console and an API key", %{bypass: bypass} do
    for missing <- ["unifi_host", "unifi_api_key"] do
      UnifiServer.start(bypass)
      Settings.delete(missing)
      assert Unifi.list_records(@zone) == {:error, :not_configured}
    end
  end

  describe "the integration API" do
    test "gets each type's own fields, under the site's id", %{bypass: bypass} do
      UnifiServer.start(bypass)

      for {record, fields} <- [
            {record(ttl: 600),
             %{"type" => "A_RECORD", "ipv4Address" => "192.0.2.10", "ttlSeconds" => 600}},
            {record(type: "AAAA", value: "2001:db8::1"),
             %{"type" => "AAAA_RECORD", "ipv6Address" => "2001:db8::1", "ttlSeconds" => 300}},
            {record(type: "CNAME", value: "host.example.com"),
             %{
               "type" => "CNAME_RECORD",
               "targetDomain" => "host.example.com",
               "ttlSeconds" => 300
             }},
            {record(type: "TXT", value: "hello"), %{"type" => "TXT_RECORD", "text" => "hello"}}
          ] do
        assert {:ok, %{id: id} = created} = Unifi.create_record(@zone, record)
        assert {created.type, created.value} == {record.type, record.value}
        assert_received {:unifi, "POST", @policies, body}
        assert body == Map.merge(fields, %{"enabled" => true, "domain" => "nas.example.com"})

        assert {:ok, %{id: ^id}} = Unifi.update_record(@zone, id, record)
        path = "#{@policies}/#{id}"
        assert_received {:unifi, "PUT", ^path, ^body}
      end
    end

    test "gets an SRV record's service and protocol apart from its domain", context do
      UnifiServer.start(context.bypass)

      srv =
        record(type: "SRV", name: "_imaps._tcp", value: "mail.example.com")
        |> Map.merge(%{priority: 0, weight: 1, port: 993})

      assert {:ok, %{id: id, name: "_imaps._tcp.example.com"}} = Unifi.create_record(@zone, srv)
      assert_received {:unifi, "POST", @policies, body}

      assert body == %{
               "type" => "SRV_RECORD",
               "enabled" => true,
               "service" => "_imaps",
               "protocol" => "_tcp",
               "domain" => "example.com",
               "serverDomain" => "mail.example.com",
               "priority" => 0,
               "weight" => 1,
               "port" => 993
             }

      below = %{srv | name: "_imaps._tcp.lab.example.com", port: 1993}
      assert {:ok, %{port: 1993}} = Unifi.update_record(@zone, id, below)

      assert {:ok, [listed]} = Unifi.list_records(@zone)

      assert listed == %{
               id: id,
               name: "_imaps._tcp.lab.example.com",
               type: "SRV",
               value: "mail.example.com",
               ttl: nil,
               priority: 0,
               weight: 1,
               port: 1993
             }
    end

    test "gets an MX record's priority, 0 included, and no TTL", %{bypass: bypass} do
      UnifiServer.start(bypass)

      mx =
        record(type: "MX", name: "@", value: "mail.example.com", ttl: 300)
        |> Map.put(:priority, 0)

      assert {:ok, %{id: id}} = Unifi.create_record(@zone, mx)
      assert_received {:unifi, "POST", @policies, body}

      assert body == %{
               "type" => "MX_RECORD",
               "enabled" => true,
               "domain" => "example.com",
               "mailServerDomain" => "mail.example.com",
               "priority" => 0
             }

      assert {:ok, [listed]} = Unifi.list_records(@zone)

      assert listed == %{
               id: id,
               name: "example.com",
               type: "MX",
               value: "mail.example.com",
               ttl: nil,
               priority: 0
             }
    end

    test "names a record under the zone, whichever way it was given", %{bypass: bypass} do
      UnifiServer.start(bypass)

      for {name, fqdn} <- [
            {"nas", "nas.example.com"},
            {"nas.example.com", "nas.example.com"},
            {"@", "example.com"}
          ],
          do: assert({:ok, %{name: ^fqdn}} = Unifi.create_record(@zone, record(name: name)))
    end

    test "lists every page, and only the zone's records", %{bypass: bypass} do
      in_zone = for n <- 1..249, do: a_policy("id_#{n}", "host#{n}.example.com")
      forward = UnifiServer.policy("f", "FORWARD_DOMAIN", %{"domain" => "vpn.example.com"})
      UnifiServer.start(bypass, policies: [a_policy("x", "nas.example.org"), forward | in_zone])

      assert {:ok, records} = Unifi.list_records(@zone)
      assert length(records) == 249

      assert List.last(records) == %{
               id: "id_249",
               name: "host249.example.com",
               type: "A",
               value: "192.0.2.10",
               ttl: 300
             }
    end

    test "gives an error for a list that stops short, not the part it got", %{bypass: bypass} do
      UnifiServer.start(bypass)

      Bypass.stub(bypass, "GET", "/proxy/network/#{@policies}", fn conn ->
        resp(conn, 200, ~s({"offset":0,"limit":200,"count":0,"totalCount":3,"data":[]}))
      end)

      assert Unifi.list_records(@zone) == {:error, "gave 0 of the 3 entries in a list"}
    end

    test "takes the site by its id too, and names the ones there are", %{bypass: bypass} do
      UnifiServer.start(bypass, policies: [a_policy("id_1", "nas.example.com")])

      Settings.set("unifi_site", UnifiServer.site_id())
      assert {:ok, [_]} = Unifi.list_records(@zone)

      Settings.set("unifi_site", "attic")

      assert Unifi.list_records(@zone) ==
               {:error, {:unifi_site_not_found, "attic", ["default"]}}
    end

    test "is not asked to write what it does not take", %{bypass: bypass} do
      UnifiServer.start(bypass)
      long = String.duplicate("a", 60) <> "." <> String.duplicate("b", 60)

      for record <- [
            record(ttl: 86_401),
            record(type: "CNAME", value: "host.example.com", ttl: 604_801),
            record(name: long),
            record(type: "CNAME", value: "#{long}.example.com")
          ] do
        assert {:error, reason} = Unifi.create_record(@zone, record)
        assert reason =~ "86400" or reason =~ "604800" or reason =~ "127 characters"
      end

      assert {:ok, _} =
               Unifi.create_record(@zone, record(type: "CNAME", value: "a.b", ttl: 86_401))

      assert_received {:unifi, "POST", @policies, %{"ttlSeconds" => 86_401}}
      refute_received {:unifi, "POST", @policies, _body}
    end

    test "is an error when it does not say what it wrote", %{bypass: bypass} do
      UnifiServer.start(bypass)
      Bypass.stub(bypass, "POST", "/proxy/network/#{@policies}", &resp(&1, 201, "{}"))
      assert Unifi.create_record(@zone, record([])) == {:error, {:unexpected_answer, %{}}}
    end

    test "deletes by id", %{bypass: bypass} do
      UnifiServer.start(bypass, policies: [a_policy("id_1", "nas.example.com")])

      assert Unifi.delete_record(@zone, "id_1") == :ok
      assert Unifi.list_records(@zone) == {:ok, []}
      assert {:error, {:api_error, 404, _}} = Unifi.delete_record(@zone, "id_1")
    end
  end

  describe "the legacy API" do
    setup %{bypass: bypass} do
      UnifiServer.start(bypass,
        version: nil,
        static_dns: [
          %{"_id" => "1", "key" => "nas.example.com", "record_type" => "A", "ttl" => 0}
          |> Map.merge(%{"value" => "192.0.2.10", "enabled" => true}),
          %{"_id" => "2", "key" => "example.com", "record_type" => "TXT", "value" => "hello"}
        ]
      )

      :ok
    end

    test "lists the zone's records, with the TTL a row has" do
      assert {:ok, [a, txt]} = Unifi.list_records(@zone)
      assert %{id: "1", name: "nas.example.com", type: "A", value: "192.0.2.10", ttl: 0} = a
      assert %{id: "2", name: "example.com", type: "TXT", value: "hello", ttl: nil} = txt
    end

    test "is not sent a type whose fields are not known" do
      for type <- ["SRV", "MX"] do
        refused = {:error, {:unifi_legacy_type, type}}
        assert Unifi.create_record(@zone, record(type: type)) == refused
        assert Unifi.update_record(@zone, "1", record(type: type)) == refused
      end

      refute_received {:unifi, "POST", _path, _body}
      refute_received {:unifi, "DELETE", _path, _body}
    end

    test "creates, replaces and deletes a record" do
      assert {:ok, %{id: id}} = Unifi.create_record(@zone, record(name: "@"))
      assert_received {:unifi, "POST", @static_dns, body}
      assert %{"record_type" => "A", "key" => "example.com", "value" => "192.0.2.10"} = body

      assert {:ok, %{id: replaced, value: "192.0.2.11"}} =
               Unifi.update_record(@zone, id, record(name: "@", value: "192.0.2.11"))

      assert Unifi.delete_record(@zone, replaced) == :ok
      assert {:ok, [_, _]} = Unifi.list_records(@zone)
    end
  end

  describe "which API is used" do
    test "follows the console's version", %{bypass: bypass} do
      for {version, path} <- [
            {"11.1.61", @policies},
            {"10.1.84", @policies},
            {"10.0.162", @static_dns},
            {"9.1.0", @static_dns},
            {nil, @static_dns}
          ] do
        UnifiServer.start(bypass, version: version)
        assert Unifi.list_records(@zone) == {:ok, []}
        assert_received {:unifi, "GET", ^path, nil}
      end
    end

    test "is not asked when Settings says", %{bypass: bypass} do
      UnifiServer.start(bypass)

      for {setting, path} <- [{"new", @policies}, {"legacy", @static_dns}] do
        Settings.set("unifi_api_version", setting)
        assert Unifi.list_records(@zone) == {:ok, []}
        assert_received {:unifi, "GET", ^path, nil}
      end

      refute_received {:unifi, "GET", "integration/v1/info", nil}
    end

    test "is an error when the console does not say, never the legacy API", %{bypass: bypass} do
      UnifiServer.start(bypass)

      for status <- [401, 403, 500] do
        Bypass.stub(
          bypass,
          "GET",
          "/proxy/network/integration/v1/info",
          &resp(&1, status, ~s({"message":"no"}))
        )

        assert Unifi.list_records(@zone) ==
                 {:error, {:unifi_version_unknown, {:api_error, status, %{"message" => "no"}}}}
      end

      Bypass.stub(
        bypass,
        "GET",
        "/proxy/network/integration/v1/info",
        &resp(&1, 200, ~s({"applicationVersion":"next"}))
      )

      assert Unifi.list_records(@zone) ==
               {:error, {:unifi_version_unknown, {:unexpected_answer, "next"}}}

      refute_received {:unifi, "GET", @static_dns, _body}
    end
  end

  describe "through Networking" do
    setup do
      provider = Application.get_env(:homelab, :internal_dns_provider)
      Application.put_env(:homelab, :internal_dns_provider, Unifi)
      on_exit(fn -> Application.put_env(:homelab, :internal_dns_provider, provider) end)

      deployment = insert(:deployment, domain: "nas.example.com")

      record =
        insert(:dns_record,
          dns_zone: insert(:dns_zone, name: "example.com", provider_zone_id: "zone_123"),
          deployment: deployment,
          name: "nas",
          value: "192.0.2.10",
          scope: :internal,
          provider_record_id: "65a1b2c3d4e5f60718293a4b"
        )

      %{deployment: deployment, record: record}
    end

    test "an app's record that is under another id is deleted there", context do
      UnifiServer.start(context.bypass, policies: [a_policy("id_2", "nas.example.com")])

      assert Networking.cleanup_deployment_dns_records(context.deployment.id) == :ok
      assert Unifi.list_records(@zone) == {:ok, []}
      assert Networking.get_dns_record(context.record.id) == {:error, :not_found}
    end

    test "an app's record that is not there is gone", context do
      UnifiServer.start(context.bypass, policies: [a_policy("id_2", "tv.example.com")])

      assert Networking.cleanup_deployment_dns_records(context.deployment.id) == :ok
      assert {:ok, [_other]} = Unifi.list_records(@zone)
      assert Networking.get_dns_record(context.record.id) == {:error, :not_found}
    end

    test "an owner's SRV records are written once, moved and removed", %{bypass: bypass} do
      UnifiServer.start(bypass, policies: [a_policy("other", "tv.example.com")])

      srv = fn name, port ->
        %{type: "SRV", name: name, value: "mail.example.com", priority: 0, weight: 1, port: port}
      end

      ensure = &Networking.ensure_internal_records("mail:1", "example.com", &1)
      specs = [srv.("_imaps._tcp", 993), srv.("_submissions._tcp", 465)]

      assert {:ok, [_, _]} = ensure.(specs)
      assert {:ok, first} = Unifi.list_records(@zone)
      assert length(first) == 3

      assert {:ok, [_, _]} = ensure.(specs)
      assert {:ok, second} = Unifi.list_records(@zone)
      assert Enum.sort(second) == Enum.sort(first)

      assert {:ok, [_, _]} = ensure.([srv.("_imaps._tcp", 143), srv.("_submissions._tcp", 465)])
      assert {:ok, moved} = Unifi.list_records(@zone)
      assert Enum.sort(for %{port: port} <- moved, do: port) == [143, 465]

      assert Networking.remove_internal_records("mail:1") == :ok
      assert {:ok, [%{id: "other"}]} = Unifi.list_records(@zone)
    end

    test "two MX records share a name, and a new priority leaves the other alone", context do
      UnifiServer.start(context.bypass)

      mx = fn host, priority ->
        %{type: "MX", name: "@", value: "#{host}.example.com", priority: priority}
      end

      ensure = &Networking.ensure_internal_records("mail:1", "example.com", &1)

      listed = fn ->
        {:ok, records} = Unifi.list_records(@zone)
        Map.new(records, &{{&1.value, &1.priority}, &1.id})
      end

      assert {:ok, [_, _]} = ensure.([mx.("mx1", 0), mx.("mx2", 10)])
      first = listed.()
      assert Map.keys(first) == [{"mx1.example.com", 0}, {"mx2.example.com", 10}]

      assert {:ok, [_, _]} = ensure.([mx.("mx1", 0), mx.("mx2", 20)])
      second = listed.()
      assert Map.keys(second) == [{"mx1.example.com", 0}, {"mx2.example.com", 20}]
      assert second[{"mx1.example.com", 0}] == first[{"mx1.example.com", 0}]
    end

    test "what goes wrong is a sentence", %{bypass: bypass, record: record} do
      UnifiServer.start(bypass)
      Settings.set("unifi_site", "attic")

      assert Networking.push_record_to_provider(record) ==
               {:error, "UniFi Network has no site attic. It has default"}

      Settings.set("unifi_api_key", "another")

      assert Networking.push_record_to_provider(record) ==
               {:error,
                "UniFi Network answered 401: Unauthorized (while asking which version it runs)"}
    end
  end
end
