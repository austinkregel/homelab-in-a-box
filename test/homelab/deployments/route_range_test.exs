defmodule Homelab.Deployments.RouteRangeTest do
  @moduledoc """
  Which addresses an app's route network gets, and what is said when there are none.
  """

  use Homelab.DataCase, async: false

  import Mox

  alias Homelab.Deployments.RouteRange
  alias Homelab.Docker.{HostRoutesStub, Network}
  alias Homelab.Settings

  setup :set_mox_global

  setup do
    Settings.reset_cache()
    on_exit(fn -> Settings.evict(RouteRange.setting()) end)
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  # A daemon outside a swarm with `networks`, a map of name => subnet, each with Traefik on it
  # and the containers `on` names for it. It refuses an overlap as Docker 27.5.1 does.
  defp daemon(networks, on \\ %{}) do
    {:ok, daemon} = Agent.start_link(fn -> networks end)
    {:ok, left} = Agent.start_link(fn -> [] end)

    stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
      answer(path, Agent.get(daemon, & &1), {on, Agent.get(left, & &1)})
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn
      "/networks/create", %{"Name" => name, "IPAM" => %{"Config" => [config]}}, _opts ->
        send_self({:created, name, config})
        Agent.get_and_update(daemon, &create(&1, name, config["Subnet"]))

      "/networks/" <> path, %{"Container" => _traefik}, _opts ->
        [name, "disconnect"] = String.split(path, "/")
        Agent.update(left, &[name | &1])
        {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn "/networks/" <> name, _opts ->
      Agent.update(daemon, &Map.delete(&1, name))
      {:ok, %{}}
    end)

    daemon
  end

  defp create(networks, name, subnet) do
    if Enum.any?(Map.values(networks), &overlap?(&1, subnet)) do
      message = "invalid pool request: Pool overlaps with other one on this address space"
      {{:error, {:http_error, 403, %{"message" => message}}}, networks}
    else
      {{:ok, %{"Id" => name}}, Map.put(networks, name, subnet)}
    end
  end

  defp overlap?(one, other) do
    [one, other] =
      for text <- [one, other], do: text |> Homelab.Networking.Cidr.parse() |> elem(1)

    Homelab.Networking.Cidr.overlap?(one, other)
  end

  defp answer("/info", _networks, _on),
    do: {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

  defp answer("/networks", networks, _on),
    do: {:ok, Enum.map(networks, fn {name, subnet} -> network(name, subnet) end)}

  defp answer("/networks/" <> name, networks, _on) do
    case networks do
      %{^name => subnet} -> {:ok, network(name, subnet)}
      _ -> {:error, {:not_found, %{}}}
    end
  end

  defp answer("/containers/json?all=true&filters=" <> filters, _networks, {on, left}) do
    %{"network" => [name]} = filters |> URI.decode_www_form() |> Jason.decode!()
    traefik = if name in left, do: [], else: ["homelab-traefik"]
    {:ok, for(c <- traefik ++ List.wrap(on[name]), do: %{"Names" => ["/" <> c]})}
  end

  defp answer("/containers/homelab-traefik/json", networks, _on) do
    on = Map.new(networks, fn {name, _subnet} -> {name, %{}} end)
    {:ok, %{"Id" => "traefik-id", "NetworkSettings" => %{"Networks" => on}}}
  end

  # `host` and `none` have no addresses.
  defp network(name, nil), do: %{"Name" => name, "Driver" => name, "IPAM" => %{"Config" => nil}}

  defp network(name, subnet) do
    %{"Name" => name, "Driver" => "bridge", "IPAM" => %{"Config" => [%{"Subnet" => subnet}]}}
  end

  defp send_self(message), do: send(Application.get_env(:homelab, :route_range_test), message)

  setup do
    Application.put_env(:homelab, :route_range_test, self())
    on_exit(fn -> Application.delete_env(:homelab, :route_range_test) end)
  end

  defp subnets(daemon), do: Agent.get(daemon, & &1)

  describe "a new route network" do
    test "gets the first free block, with its gateway" do
      daemon(%{"bridge" => "172.17.0.0/16"})

      assert :ok = Network.ensure_for_workload("homelab_route_1")
      assert :ok = Network.ensure_for_workload("homelab_route_2")

      assert_received {:created, "homelab_route_1",
                       %{"Subnet" => "10.201.0.0/26", "Gateway" => "10.201.0.1"}}

      assert_received {:created, "homelab_route_2",
                       %{"Subnet" => "10.201.0.64/26", "Gateway" => "10.201.0.65"}}
    end

    test "fills the gap a removed one left" do
      daemon =
        daemon(%{"homelab_route_1" => "10.201.0.0/26", "homelab_route_3" => "10.201.0.128/26"})

      assert :ok = RouteRange.create("homelab_route_4")
      assert subnets(daemon)["homelab_route_4"] == "10.201.0.64/26"
    end

    test "passes over a network and a route of something else in the range" do
      daemon = daemon(%{"mine" => "10.201.0.0/24"})
      HostRoutesStub.stage("10.201.1.0/24 via 192.168.1.2 dev eth0\n10.201.2.9 dev wg0")

      assert :ok = RouteRange.create("homelab_route_1")
      assert subnets(daemon)["homelab_route_1"] == "10.201.2.64/26"
    end

    test "is left as it is when it is there already" do
      daemon(%{"homelab_route_1" => "172.30.0.0/16"})
      assert :ok = RouteRange.create("homelab_route_1")
      refute_received {:created, _, _}
    end

    test "no two made at once have the same block" do
      daemon = daemon(%{})

      1..20
      |> Enum.map(fn n ->
        Task.async(fn ->
          Process.put(:docker_client, Homelab.Mocks.DockerClient)
          RouteRange.create("homelab_route_#{n}")
        end)
      end)
      |> Task.await_many()
      |> Enum.each(&assert(&1 == :ok))

      assert daemon |> subnets() |> Map.values() |> Enum.uniq() |> length() == 20
      for _ <- 1..20, do: assert_received({:created, _, _})
      refute_received {:created, _, _}
    end
  end

  # Something other than HIAB made a network between the list and the create.
  describe "a block Docker says is taken" do
    defp made_meanwhile(daemon, name, subnet) do
      test = self()
      {:ok, first?} = Agent.start_link(fn -> true end)

      stub(Homelab.Mocks.DockerClient, :post, fn "/networks/create", body, _opts ->
        [config] = body["IPAM"]["Config"]
        send(test, {:created, body["Name"], config})

        if Agent.get_and_update(first?, &{&1, false}) and name,
          do: Agent.update(daemon, &Map.put(&1, name, subnet))

        if name,
          do: Agent.get_and_update(daemon, &create(&1, body["Name"], config["Subnet"])),
          else: {:error, {:http_error, 403, %{"message" => "Pool overlaps with other one"}}}
      end)
    end

    test "has the networks read again, and the next one used" do
      daemon = daemon(%{})
      made_meanwhile(daemon, "theirs", "10.201.0.0/25")

      assert :ok = RouteRange.create("homelab_route_1")
      assert subnets(daemon)["homelab_route_1"] == "10.201.0.128/26"
    end

    test "fails with Docker's words when nothing shows who has it" do
      %{} |> daemon() |> made_meanwhile(nil, nil)

      assert {:error, {:network_create_failed, {:http_error, 403, %{"message" => message}}}} =
               RouteRange.create("homelab_route_1")

      assert message =~ "Pool overlaps"
      assert_received {:created, _, _}
      refute_received {:created, _, _}
    end
  end

  describe "without a free block no network is made, and the message says" do
    defp refused do
      assert {:error, {:no_route_addresses, message}} = RouteRange.create("homelab_route_9")
      refute_received {:created, _, _}
      message
    end

    test "which route covers the range, and where to change it" do
      daemon(%{})
      HostRoutesStub.stage("10.0.0.0/8 via 192.168.1.2 dev eth0")

      message = refused()
      assert message =~ ~s(The route "10.0.0.0/8 via 192.168.1.2 dev eth0" covers all of)
      assert message =~ "10.201.0.0/16"
      assert message =~ "Settings → Infrastructure → App network addresses"
      assert message =~ RouteRange.doc_url()
    end

    test "which Docker network covers it, once, though it has a route too" do
      daemon(%{"theirs" => "10.201.0.0/16"})
      HostRoutesStub.stage("10.201.0.0/16 dev br-1 scope link  src 10.201.0.1")

      message = refused()
      assert message =~ "The Docker network theirs (10.201.0.0/16) covers all of 10.201.0.0/16"
      refute message =~ "the route"
    end

    test "that the range is full, and what besides app networks is in it" do
      {:ok, _} = Settings.set(RouteRange.setting(), "10.201.0.0/24")

      apps = for n <- 0..2, into: %{}, do: {"homelab_route_#{n}", "10.201.0.#{n * 64}/26"}
      daemon(Map.put(apps, "homelab_route_3", "10.201.0.192/26"))
      message = refused()
      assert message =~ "No addresses are left in 10.201.0.0/24"
      refute message =~ "Besides"

      daemon(apps)
      HostRoutesStub.stage("10.201.0.200 dev wg0")

      assert refused() =~
               ~s(Besides app networks these are in it: the route "10.201.0.200 dev wg0")
    end

    test "that the routes could not be read" do
      daemon(%{})
      HostRoutesStub.stage(fn -> {:error, {:image_pull_failed, :timeout}} end)

      message = refused()
      assert message =~ "could not read this host's routes"
      assert message =~ "image_pull_failed"
      assert message =~ RouteRange.doc_url()
    end
  end

  describe "the host's routes" do
    defp counted(output) do
      test = self()

      HostRoutesStub.stage(fn ->
        send(test, :read)
        Homelab.Docker.HostRoutes.parse(Agent.get(output, & &1))
      end)
    end

    setup do
      previous = Application.get_env(:homelab, :host_routes_ms)
      Application.put_env(:homelab, :host_routes_ms, 60_000)
      RouteRange.forget_routes()

      on_exit(fn ->
        Application.put_env(:homelab, :host_routes_ms, previous)
        RouteRange.forget_routes()
      end)
    end

    test "are read once for networks made one after the other" do
      {:ok, output} = Agent.start_link(fn -> "" end)
      daemon(%{})
      counted(output)

      for n <- 1..5, do: assert(:ok = RouteRange.create("homelab_route_#{n}"))
      assert_received :read
      refute_received :read
    end

    test "are read again before a network is refused for one that may be gone" do
      {:ok, output} = Agent.start_link(fn -> "10.0.0.0/8 dev eth0" end)
      daemon(%{})
      counted(output)

      assert {:error, {:no_route_addresses, _}} = RouteRange.create("homelab_route_1")
      Agent.update(output, fn _ -> "" end)
      assert :ok = RouteRange.create("homelab_route_1")
    end
  end

  describe "choosing another range" do
    test "one that is no private, aligned IPv4 range of a /24 or larger is refused" do
      for {text, why} <- [
            {"", "no range of IPv4 addresses"},
            {"10.5.0.0", "no range of IPv4 addresses"},
            {"fd00::/16", "no range of IPv4 addresses"},
            {"10.5.1.0/16", "is 10.5.0.0/16"},
            {"10.5.0.0/25", "too small"},
            {"172.0.0.0/8", "not for private networks"},
            {"100.64.0.0/16", "not for private networks"}
          ] do
        assert {:error, message} = RouteRange.put(text)
        assert {text, message =~ why} == {text, true}
      end

      assert RouteRange.get() == "10.201.0.0/16"
    end

    test "one that overlaps what the host has is refused, by name" do
      daemon(%{"theirs" => "10.50.0.0/24"})
      HostRoutesStub.stage("10.60.0.0/16 dev wg0\n10.50.0.0/24 dev br-1")

      assert {:error, message} = RouteRange.put("10.50.0.0/16")
      assert message =~ "the Docker network theirs (10.50.0.0/24)"
      refute message =~ "route"

      assert {:error, message} = RouteRange.put("10.60.5.0/24")
      assert message =~ ~s(the route "10.60.0.0/16 dev wg0")
      assert RouteRange.get() == "10.201.0.0/16"
    end

    test "the app networks that are in it do not count against it" do
      daemon(%{"homelab_route_1" => "10.201.0.0/26"})
      HostRoutesStub.stage("10.201.0.0/26 dev br-1\nlocal 10.201.0.1 dev br-1 table local")

      assert :ok = RouteRange.put(" 10.201.0.0/20 ")
      assert RouteRange.get() == "10.201.0.0/20"
    end

    test "nothing is saved when the routes cannot be read" do
      daemon(%{})
      HostRoutesStub.stage(fn -> {:error, :no_helper} end)
      assert {:error, message} = RouteRange.put("10.60.0.0/16")
      assert message =~ "was not saved"
      assert RouteRange.get() == "10.201.0.0/16"
    end

    test "the networks made from then on are in it" do
      daemon = daemon(%{"homelab_route_1" => "10.201.0.0/26"})
      assert :ok = RouteRange.put("10.60.0.0/16")
      assert :ok = RouteRange.create("homelab_route_2")

      assert subnets(daemon) == %{
               "homelab_route_1" => "10.201.0.0/26",
               "homelab_route_2" => "10.60.0.0/26"
             }
    end
  end

  describe "renew/1" do
    setup do
      {:ok, _} = Settings.set(RouteRange.setting(), "10.60.0.0/16")
      :ok
    end

    test "gives a network no app is on addresses in the range" do
      daemon = daemon(%{"homelab_route_1" => "10.201.0.0/26"})
      assert :ok = RouteRange.renew("homelab_route_1")
      assert subnets(daemon) == %{"homelab_route_1" => "10.60.0.0/26"}
    end

    test "leaves one a container is on, and one that is in the range" do
      networks = %{"homelab_route_1" => "10.201.0.0/26", "homelab_route_2" => "10.60.3.0/26"}
      daemon = daemon(networks, %{"homelab_route_1" => ["the-app"]})

      for name <- ["homelab_route_1", "homelab_route_2", "homelab_route_3"],
          do: assert(:ok = RouteRange.renew(name))

      assert subnets(daemon) == networks
    end

    test "keeps the one there is when the range has no free block" do
      daemon = daemon(%{"homelab_route_1" => "10.201.0.0/26"})
      HostRoutesStub.stage("10.60.0.0/16 dev wg0")
      assert {:error, {:no_route_addresses, _}} = RouteRange.renew("homelab_route_1")
      assert subnets(daemon) == %{"homelab_route_1" => "10.201.0.0/26"}
    end
  end
end
