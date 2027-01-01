defmodule Homelab.Docker.HostRoutesTest do
  use ExUnit.Case, async: true

  alias Homelab.Docker.HostRoutes
  alias Homelab.Networking.Cidr

  # What BusyBox prints in a helper container on the host's network.
  @output """
  default via 192.168.1.1 dev eth0
  0.0.0.0/1 via 10.8.0.1 dev tun0
  128.0.0.0/1 via 10.8.0.1 dev tun0
  10.201.4.0/22 via 192.168.1.2 dev eth0
  192.168.1.0/24 dev eth0 scope link  src 192.168.1.10
  unreachable 10.99.0.0/16
  100.64.0.7 dev tailscale0 table 52
  local 192.168.1.10 dev eth0 table local scope host  src 192.168.1.10
  broadcast 192.168.1.255 dev eth0 table local scope link  src 192.168.1.10
  """

  test "parse/1 has every route but the default one and its halves" do
    assert {:ok, routes} = HostRoutes.parse(@output)

    assert Enum.map(routes, &Cidr.to_string(&1.block)) == [
             "10.201.4.0/22",
             "192.168.1.0/24",
             "10.99.0.0/16",
             "100.64.0.7/32",
             "192.168.1.10/32",
             "192.168.1.255/32"
           ]

    assert hd(routes).text == "10.201.4.0/22 via 192.168.1.2 dev eth0"
  end

  test "parse/1 does not pass over a line it cannot read" do
    assert HostRoutes.parse("10.0.0.0/8 dev eth0\nip: RTNETLINK answers: denied") ==
             {:error, {:unreadable_route, "ip: RTNETLINK answers: denied"}}
  end
end
