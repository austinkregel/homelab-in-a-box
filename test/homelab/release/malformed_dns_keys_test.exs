defmodule Homelab.Release.MalformedDnsKeysTest do
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Release.MalformedDnsKeys
  alias Homelab.Settings
  alias Homelab.TestFixtures.UnifiServer

  @cloudflare_id "023e105f4ecef8ad9ca31a8372d0c353"

  setup do
    bypass = Bypass.open()

    UnifiServer.start(bypass,
      policies: [
        a_policy("1", "nas.example.com", "10.0.0.1"),
        a_policy("2", "nas.#{@cloudflare_id}", "10.0.0.2")
      ]
    )

    %{bypass: bypass}
  end

  defp a_policy(id, name, address) do
    UnifiServer.policy(id, "A_RECORD", %{
      "domain" => name,
      "ipv4Address" => address,
      "ttlSeconds" => 300
    })
  end

  test "lists the records named after a zone's Cloudflare id" do
    insert(:dns_zone, name: "example.com", provider_zone_id: @cloudflare_id)
    insert(:dns_zone, name: "example.org", provider_zone_id: nil)

    assert MalformedDnsKeys.list() ==
             {:ok, [%{id: "2", name: "nas.#{@cloudflare_id}", type: "A", value: "10.0.0.2"}]}
  end

  test "is an error when UniFi cannot be read, not an empty list", %{bypass: bypass} do
    insert(:dns_zone, name: "example.com", provider_zone_id: @cloudflare_id)

    Bypass.stub(bypass, "GET", "/proxy/network/integration/v1/sites", fn conn ->
      Plug.Conn.resp(conn, 403, "")
    end)

    assert MalformedDnsKeys.list() == {:error, "UniFi Network answered 403"}

    Settings.delete("unifi_api_key")
    assert MalformedDnsKeys.list() == {:error, "UniFi Network has no address or credentials"}
  end
end
