defmodule Homelab.Release.MalformedDnsKeysTest do
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Release.MalformedDnsKeys
  alias Homelab.Settings
  alias Homelab.TestFixtures.ApiServer

  @cloudflare_id "023e105f4ecef8ad9ca31a8372d0c353"

  setup do
    bypass = Bypass.open()

    base_url =
      ApiServer.unifi(bypass,
        records: [
          %{
            "_id" => "1",
            "key" => "nas.example.com",
            "record_type" => "A",
            "value" => "10.0.0.1"
          },
          %{
            "_id" => "2",
            "key" => "nas.#{@cloudflare_id}",
            "record_type" => "A",
            "value" => "10.0.0.2"
          }
        ]
      )

    Settings.init_cache()
    Settings.set("unifi_host", base_url)
    Settings.set("unifi_api_key", "test-api-key")
    Settings.set("unifi_api_version", "legacy")

    %{bypass: bypass}
  end

  test "lists the records named after a zone's Cloudflare id" do
    insert(:dns_zone, name: "example.com", provider_zone_id: @cloudflare_id)
    insert(:dns_zone, name: "example.org", provider_zone_id: nil)

    assert MalformedDnsKeys.list() ==
             {:ok, [%{id: "2", name: "nas.#{@cloudflare_id}", type: "A", value: "10.0.0.2"}]}
  end

  test "is an error when UniFi cannot be read, not an empty list", %{bypass: bypass} do
    insert(:dns_zone, name: "example.com", provider_zone_id: @cloudflare_id)

    Bypass.stub(bypass, "GET", "/proxy/network/v2/api/site/default/static-dns", fn conn ->
      Plug.Conn.resp(conn, 401, "")
    end)

    assert MalformedDnsKeys.list() == {:error, "UniFi Network answered 401"}

    Settings.delete("unifi_api_key")
    assert MalformedDnsKeys.list() == {:error, "UniFi Network has no address or credentials"}
  end
end
