defmodule Homelab.Deployments.NetworkRangeTest do
  @moduledoc """
  Which addresses the networks of apps and spaces get, and what is said when there are none.
  """

  use Homelab.DataCase, async: false

  import Mox

  alias Homelab.Deployments.NetworkRange
  alias Homelab.Docker.{HostRoutes, HostRoutesStub, KnownRoutes, Network}
  alias Homelab.Networking.Cidr
  alias Homelab.Settings
  alias Homelab.StackDaemon

  setup :set_mox_global

  setup do
    Settings.reset_cache()
    on_exit(fn -> Settings.evict(NetworkRange.setting()) end)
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
      for text <- [one, other], do: text |> Cidr.parse() |> elem(1)

    Cidr.overlap?(one, other)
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

  defp send_self(message), do: send(Application.get_env(:homelab, :network_range_test), message)

  setup do
    Application.put_env(:homelab, :network_range_test, self())
    on_exit(fn -> Application.delete_env(:homelab, :network_range_test) end)
  end

  defp subnets(daemon), do: Agent.get(daemon, & &1)

  describe "a new route network" do
    test "gets the first free block, with its gateway" do
      daemon(%{"bridge" => "172.17.0.0/16"})

      assert :ok = Network.ensure_for_workload("homelab_route_1")
      assert :ok = Network.ensure_for_workload("homelab_route_2")

      assert_received {:created, "homelab_route_1",
                       %{"Subnet" => "172.16.0.0/26", "Gateway" => "172.16.0.1"}}

      assert_received {:created, "homelab_route_2",
                       %{"Subnet" => "172.16.0.64/26", "Gateway" => "172.16.0.65"}}
    end

    test "fills the gap a removed one left" do
      daemon =
        daemon(%{"homelab_route_1" => "172.16.0.0/26", "homelab_route_3" => "172.16.0.128/26"})

      assert :ok = NetworkRange.create("homelab_route_4", :apps)
      assert subnets(daemon)["homelab_route_4"] == "172.16.0.64/26"
    end

    test "passes over a network and a route of something else in the range" do
      daemon = daemon(%{"mine" => "172.16.0.0/24"})
      HostRoutesStub.stage("172.16.1.0/24 via 192.168.1.2 dev eth0\n172.16.2.9 dev wg0")

      assert :ok = NetworkRange.create("homelab_route_1", :apps)
      assert subnets(daemon)["homelab_route_1"] == "172.16.2.64/26"
    end

    test "is left as it is when it is there already" do
      daemon(%{"homelab_route_1" => "172.30.0.0/16"})
      assert :ok = NetworkRange.create("homelab_route_1", :apps)
      refute_received {:created, _, _}
    end

    test "no two made at once have the same block" do
      daemon = daemon(%{})

      1..20
      |> Enum.map(fn n ->
        Task.async(fn ->
          Process.put(:docker_client, Homelab.Mocks.DockerClient)
          NetworkRange.create("homelab_route_#{n}", :apps)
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
      made_meanwhile(daemon, "theirs", "172.16.0.0/25")

      assert :ok = NetworkRange.create("homelab_route_1", :apps)
      assert subnets(daemon)["homelab_route_1"] == "172.16.0.128/26"
    end

    test "fails with Docker's words when nothing shows who has it" do
      %{} |> daemon() |> made_meanwhile(nil, nil)

      assert {:error, {:network_create_failed, {:http_error, 403, %{"message" => message}}}} =
               NetworkRange.create("homelab_route_1", :apps)

      assert message =~ "Pool overlaps"
      assert_received {:created, _, _}
      refute_received {:created, _, _}
    end
  end

  describe "the network of a space" do
    test "is the next 256 addresses of the upper half, out of the range apps trust" do
      daemon = daemon(%{"homelab_route_1" => "172.16.0.0/26"})
      assert :ok = Network.ensure_for_workload("homelab_tenant_films")
      assert :ok = Network.ensure_for_workload("homelab_tenant_music")

      assert_received {:created, "homelab_tenant_films",
                       %{"Subnet" => "172.16.128.0/24", "Gateway" => "172.16.128.1"}}

      assert subnets(daemon)["homelab_tenant_music"] == "172.16.129.0/24"

      {:ok, %{apps: trusted}} = NetworkRange.halves(NetworkRange.get())

      for space <- ~w(films music),
          do: refute(overlap?(trusted.range, subnets(daemon)["homelab_tenant_#{space}"]))
    end

    test "gets its block beside an app's that is made at the same time" do
      daemon = daemon(%{})

      1..10
      |> Enum.flat_map(&["homelab_route_#{&1}", "homelab_tenant_s#{&1}"])
      |> Enum.map(fn name ->
        Task.async(fn ->
          Process.put(:docker_client, Homelab.Mocks.DockerClient)
          Network.ensure_for_workload(name)
        end)
      end)
      |> Task.await_many()
      |> Enum.each(&assert(&1 == :ok))

      subnets = subnets(daemon)
      assert map_size(subnets) == 20
      for _ <- 1..20, do: assert_received({:created, _, _})
      refute_received {:created, _, _}
    end

    test "stays as it is for the next app in it, with no free block and no routes to read" do
      daemon = daemon(%{"homelab_tenant_old" => "172.20.0.0/16", "theirs" => "172.16.0.0/16"})
      HostRoutesStub.stage(fn -> {:error, :no_helper} end)

      assert :ok = Network.ensure_for_workload("homelab_tenant_old")
      assert subnets(daemon)["homelab_tenant_old"] == "172.20.0.0/16"
      refute_received {:created, _, _}
    end

    test "is not made with addresses of Docker's choice when there is no free block" do
      daemon(%{"theirs" => "172.16.128.0/17"})
      assert {:error, "" <> message} = Network.ensure_for_workload("homelab_tenant_new")
      assert message =~ "theirs (172.16.128.0/17) covers all of 172.16.128.0/17"
      assert message =~ "range for spaces"
      refute_received {:created, _, _}
    end
  end

  test "HIAB's own network, and one it does not know, get Docker's addresses" do
    for name <- ["homelab-iab-internal", "bridge", "something"],
        do: assert(NetworkRange.kind(name) == nil)
  end

  test "each half has room for so many" do
    assert NetworkRange.halves("172.16.0.0/16") ==
             {:ok,
              %{
                apps: %{range: "172.16.0.0/17", room: 512},
                spaces: %{range: "172.16.128.0/17", room: 128}
              }}

    assert {:ok, %{apps: %{room: 32}, spaces: %{range: "10.60.8.0/21", room: 8}}} =
             NetworkRange.halves("10.60.0.0/20")

    assert {:error, _} = NetworkRange.halves("10.60.0.0/21")
  end

  describe "without a free block no network is made, and the message says" do
    defp refused(name \\ "homelab_route_99", kind \\ :apps) do
      assert {:error, "" <> message} = NetworkRange.create(name, kind)
      refute_received {:created, _, _}
      message
    end

    # As many as these numbers, each in the block with its number in 172.16.0.0/20.
    defp apps(numbers) do
      for n <- numbers,
          into: %{},
          do: {"homelab_route_#{n}", "172.16.#{div(n, 4)}.#{rem(n, 4) * 64}/26"}
    end

    defp spaces(numbers),
      do: for(n <- numbers, into: %{}, do: {"homelab_tenant_s#{n}", "172.16.#{8 + n}.0/24"})

    test "which route covers the half for apps, and where to change it" do
      daemon(%{})
      HostRoutesStub.stage("172.16.0.0/12 via 192.168.1.2 dev eth0")

      message = refused()

      assert message =~
               ~s(The route "172.16.0.0/12 via 192.168.1.2 dev eth0" covers all of 172.16.0.0/17, the half of HIAB's range for apps)

      assert message =~ "Settings → Infrastructure → Network addresses"
      assert message =~ NetworkRange.doc_url()
    end

    test "which Docker network covers it, once, though it has a route too" do
      daemon(%{"theirs" => "172.16.0.0/16"})
      HostRoutesStub.stage("172.16.0.0/16 dev br-1 scope link  src 172.16.0.1")

      message = refused()
      assert message =~ "The Docker network theirs (172.16.0.0/16) covers all of 172.16.0.0/17"
      refute message =~ "the route"
    end

    test "which half is full, and what is in it that is not HIAB's" do
      {:ok, _} = Settings.set(NetworkRange.setting(), "172.16.0.0/20")
      apps = apps(0..31)

      daemon(apps)
      message = refused()

      assert message =~
               "No addresses are left in 172.16.0.0/21, the half of HIAB's range for apps"

      refute message =~ "in it too"

      # The space came before this range did, with addresses that Docker chose.
      apps
      |> Map.drop(["homelab_route_0", "homelab_route_1"])
      |> Map.put("homelab_tenant_old", "172.16.0.0/26")
      |> daemon()

      HostRoutesStub.stage("172.16.0.100 dev wg0")
      message = refused()

      assert message =~
               "These are in it too: the Docker network homelab_tenant_old (172.16.0.0/26)"

      assert message =~ ~s(the route "172.16.0.100 dev wg0")

      daemon(spaces(0..7))
      message = refused("homelab_tenant_new", :spaces)
      assert message =~ "left in 172.16.8.0/21, the half of HIAB's range for spaces"
      refute message =~ "in it too"
    end

    test "nothing about the half that still has room" do
      {:ok, _} = Settings.set(NetworkRange.setting(), "172.16.0.0/20")

      daemon = daemon(apps(0..31))
      assert :ok = NetworkRange.create("homelab_tenant_new", :spaces)
      assert subnets(daemon)["homelab_tenant_new"] == "172.16.8.0/24"

      daemon = daemon(spaces(0..7))
      assert :ok = NetworkRange.create("homelab_route_1", :apps)
      assert subnets(daemon)["homelab_route_1"] == "172.16.0.0/26"
    end

    test "that the routes could not be read" do
      daemon(%{})
      HostRoutesStub.stage(fn -> {:error, {:image_pull_failed, :timeout}} end)

      message = refused()
      assert message =~ "could not read this host's routes"
      assert message =~ "image_pull_failed"
      assert message =~ NetworkRange.doc_url()
    end
  end

  describe "the host's routes" do
    defp counted(output) do
      test = self()

      HostRoutesStub.stage(fn ->
        send(test, :read)
        HostRoutes.parse(Agent.get(output, & &1))
      end)
    end

    setup do
      previous = Application.get_env(:homelab, :host_routes_ms)
      Application.put_env(:homelab, :host_routes_ms, 60_000)
      KnownRoutes.forget()

      on_exit(fn ->
        Application.put_env(:homelab, :host_routes_ms, previous)
        KnownRoutes.forget()
      end)
    end

    test "are read once for networks made one after the other" do
      {:ok, output} = Agent.start_link(fn -> "" end)
      daemon(%{})
      counted(output)

      for n <- 1..5, do: assert(:ok = NetworkRange.create("homelab_route_#{n}", :apps))
      assert_received :read
      refute_received :read
    end

    test "are read again before a network is refused for one that may be gone" do
      {:ok, output} = Agent.start_link(fn -> "172.16.0.0/12 dev eth0" end)
      daemon(%{})
      counted(output)

      assert {:error, "" <> _} = NetworkRange.create("homelab_route_1", :apps)
      Agent.update(output, fn _ -> "" end)
      assert :ok = NetworkRange.create("homelab_route_1", :apps)
    end

    test "are not waited for by what has other work to do, which has them a pass later" do
      StackDaemon.put_env(:host_routes_in, :background)
      test = self()
      daemon(%{})

      HostRoutesStub.stage(fn ->
        send(test, {:reading, self()})
        receive do: (:read -> {:ok, []})
      end)

      for _ask <- 1..3 do
        assert {:error, message} = NetworkRange.create("homelab_route_1", :apps, :known)
        assert message =~ "HIAB is reading the routes of this host"
      end

      assert_receive {:reading, reader}
      ended = Process.monitor(reader)
      send(reader, :read)
      assert_receive {:DOWN, ^ended, :process, ^reader, :normal}

      assert :ok = NetworkRange.create("homelab_route_1", :apps, :known)
      refute_received {:reading, _another}
    end

    # Ten apps without their network ask in every pass of the reconciler.
    test "are read once a minute at most while there is no free block, or they cannot be read" do
      StackDaemon.put_env(:host_routes_again_ms, 60_000)
      test = self()
      daemon(%{})

      for answer <- [
            fn -> HostRoutes.parse("172.16.0.0/12 dev eth0") end,
            fn -> {:error, {:no_answer_within, 30_000}} end
          ] do
        KnownRoutes.forget()

        HostRoutesStub.stage(fn ->
          send(test, :read)
          answer.()
        end)

        for n <- 1..10 do
          name = "homelab_route_#{n}"
          assert {:error, "" <> _} = NetworkRange.create(name, :apps, :known)
          assert {[^name], "" <> _} = NetworkRange.without_room([name])
        end

        assert_received :read
        refute_received :read
      end
    end
  end

  describe "what is saved as the range and is none" do
    for saved <- ["", "garbage", "172.16.0.0", "8.8.0.0/16"] do
      test "#{inspect(saved)} makes no network, and the message says where it is changed" do
        daemon = daemon(%{"homelab_route_8" => "172.16.0.0/26"})
        {:ok, _} = Settings.set(NetworkRange.setting(), unquote(saved))

        for result <- [
              NetworkRange.create("homelab_route_7", :apps),
              NetworkRange.create("homelab_tenant_media", :spaces, :known),
              NetworkRange.renew("homelab_route_8")
            ] do
          assert {:error, message} = result
          assert message =~ "The range that is saved for networks cannot be used."
          assert message =~ "Settings → Infrastructure → Network addresses"
        end

        assert {["homelab_route_7"], "The range that is saved" <> _} =
                 NetworkRange.without_room(["homelab_route_7"])

        assert Map.keys(subnets(daemon)) == ["homelab_route_8"]
      end
    end
  end

  describe "without_room/1" do
    test "has those that need a block, and not one that has its own in the range" do
      HostRoutesStub.stage("172.16.0.0/14 via 192.168.1.2 dev eth0")
      daemon(%{"homelab_route_1" => "172.16.0.0/26", "homelab_route_2" => "10.60.0.0/26"})
      names = for n <- 1..3, do: "homelab_route_#{n}"

      assert {["homelab_route_2", "homelab_route_3"], message} = NetworkRange.without_room(names)
      assert message =~ "172.16.0.0/14 via"

      HostRoutesStub.stage("")
      assert NetworkRange.without_room(names) == :none
    end
  end

  describe "choosing another range" do
    test "one that is no private, aligned IPv4 range of a /20 or larger is refused" do
      for {text, why} <- [
            {"", "no range of IPv4 addresses"},
            {"10.5.0.0", "no range of IPv4 addresses"},
            {"fd00::/16", "no range of IPv4 addresses"},
            {"10.5.1.0/16", "is 10.5.0.0/16"},
            {"10.5.0.0/21", "too small"},
            {"172.0.0.0/8", "not for private networks"},
            {"100.64.0.0/16", "not for private networks"}
          ] do
        assert {:error, message} = NetworkRange.put(text)
        assert {text, message =~ why} == {text, true}
      end

      assert NetworkRange.get() == "172.16.0.0/16"
    end

    test "one that overlaps what the host has is refused, by name" do
      daemon(%{"theirs" => "10.50.0.0/24"})
      HostRoutesStub.stage("10.60.0.0/16 dev wg0\n10.50.0.0/24 dev br-1")

      assert {:error, message} = NetworkRange.put("10.50.0.0/16")
      assert message =~ "the Docker network theirs (10.50.0.0/24)"
      refute message =~ "route"

      assert {:error, message} = NetworkRange.put("10.60.16.0/20")
      assert message =~ ~s(the route "10.60.0.0/16 dev wg0")
      assert NetworkRange.get() == "172.16.0.0/16"
    end

    test "the app networks that are in it do not count against it" do
      daemon(%{"homelab_route_1" => "172.16.0.0/26"})
      HostRoutesStub.stage("172.16.0.0/26 dev br-1\nlocal 172.16.0.1 dev br-1 table local")

      assert :ok = NetworkRange.put(" 172.16.0.0/20 ")
      assert NetworkRange.get() == "172.16.0.0/20"
    end

    test "a space's network may be in the upper half, and is in the way in the lower one" do
      daemon(%{"homelab_tenant_films" => "172.16.128.0/24"})
      assert :ok = NetworkRange.put("172.16.0.0/16")

      assert {:error, message} = NetworkRange.put("172.16.128.0/17")
      assert message =~ "the Docker network homelab_tenant_films (172.16.128.0/24)"

      daemon(%{"homelab_tenant_old" => "172.20.0.0/16"})
      assert {:error, message} = NetworkRange.put("172.20.0.0/16")
      assert message =~ "homelab_tenant_old (172.20.0.0/16)"
    end

    test "nothing is saved when the routes cannot be read" do
      daemon(%{})
      HostRoutesStub.stage(fn -> {:error, :no_helper} end)
      assert {:error, message} = NetworkRange.put("10.60.0.0/16")
      assert message =~ "was not saved"
      assert NetworkRange.get() == "172.16.0.0/16"
    end

    test "the networks made from then on are in it" do
      daemon = daemon(%{"homelab_route_1" => "172.16.0.0/26"})
      assert :ok = NetworkRange.put("10.60.0.0/16")
      assert :ok = NetworkRange.create("homelab_route_2", :apps)

      assert subnets(daemon) == %{
               "homelab_route_1" => "172.16.0.0/26",
               "homelab_route_2" => "10.60.0.0/26"
             }
    end
  end

  describe "the range HOMELAB_NETWORK_RANGE names" do
    setup do
      # What was refused and logged in another test.
      :persistent_term.erase(NetworkRange)
      on_exit(fn -> System.delete_env("HOMELAB_NETWORK_RANGE") end)
    end

    defp named(range), do: System.put_env("HOMELAB_NETWORK_RANGE", range)

    defp logged(fun) do
      {result, log} = ExUnit.CaptureLog.with_log(fun)
      {result, length(String.split(log, "HOMELAB_NETWORK_RANGE cannot be used")) - 1}
    end

    test "has the first networks made in it, and is saved" do
      daemon = daemon(%{"bridge" => "172.17.0.0/16"})
      named(" 10.60.0.0/16 ")
      assert NetworkRange.pending?()
      assert NetworkRange.get() == "10.60.0.0/16"

      assert :ok = Network.ensure_for_workload("homelab_route_1")
      assert :ok = Network.ensure_for_workload("homelab_tenant_films", :known)
      assert subnets(daemon)["homelab_route_1"] == "10.60.0.0/26"
      assert subnets(daemon)["homelab_tenant_films"] == "10.60.128.0/24"

      # Gone from .env, the networks made later are beside them.
      assert Settings.get(NetworkRange.setting()) == "10.60.0.0/16"
      System.delete_env("HOMELAB_NETWORK_RANGE")
      assert NetworkRange.get() == "10.60.0.0/16"
    end

    test "does not count once one is saved, and is not looked at" do
      {:ok, _} = Settings.set(NetworkRange.setting(), "10.70.0.0/16")
      daemon = daemon(%{})

      for range <- ["10.60.0.0/16", "garbage"] do
        named(range)
        refute NetworkRange.pending?()
        assert :ok = Network.settle_range()
      end

      assert :ok = NetworkRange.create("homelab_route_1", :apps)
      assert subnets(daemon)["homelab_route_1"] == "10.70.0.0/26"
    end

    test "is none when it is blank" do
      for blank <- ["", "  "] do
        named(blank)
        refute NetworkRange.pending?()
        assert NetworkRange.get() == "172.16.0.0/16"
      end
    end

    for {range, why} <- [
          {"garbage", "no range of IPv4 addresses"},
          {"10.60.0.0/24", "too small"},
          {"8.8.0.0/16", "not for private networks"},
          {"10.50.0.0/16", "the Docker network theirs (10.50.0.0/24)"},
          {"10.61.0.0/16", "the route \"10.61.4.0/24 dev wg0\""}
        ] do
      test "makes no network when it is #{range}, and says once in the log why" do
        daemon = daemon(%{"theirs" => "10.50.0.0/24"})
        HostRoutesStub.stage("10.61.4.0/24 dev wg0")
        named(unquote(range))

        {results, times} =
          logged(fn ->
            [
              Network.settle_range(),
              NetworkRange.create("homelab_route_1", :apps),
              NetworkRange.create("homelab_tenant_films", :spaces, :known)
            ]
          end)

        for {:error, message} <- results do
          assert message =~ "HOMELAB_NETWORK_RANGE cannot be used."
          assert message =~ unquote(why)
          assert message =~ "Settings → Infrastructure → Network addresses"
          assert NetworkRange.refusal() == {unquote(range), message}
        end

        assert {length(results), times} == {3, 1}
        assert {["homelab_route_1"], "" <> _} = NetworkRange.without_room(["homelab_route_1"])
        assert Map.keys(subnets(daemon)) == ["theirs"]
        assert Settings.get(NetworkRange.setting()) == nil

        # Another one saved in Settings takes its place.
        assert :ok = NetworkRange.put("10.70.0.0/16")
        assert NetworkRange.refusal() == nil
        assert :ok = NetworkRange.create("homelab_route_1", :apps)
      end
    end

    test "is refused once in the log, in whatever order the networks and routes are listed" do
      named("10.60.0.0/16")
      networks = [network("theirs", "10.60.1.0/24"), network("mine", "10.60.0.0/24")]
      routes = ["10.60.8.0/24 dev wg1", "10.60.4.0/24 dev wg0"]

      {results, times} =
        logged(fn ->
          for order <- [& &1, &Enum.reverse/1] do
            stub(Homelab.Mocks.DockerClient, :get, fn "/networks", _opts ->
              {:ok, order.(networks)}
            end)

            routes |> order.() |> Enum.join("\n") |> HostRoutesStub.stage()
            NetworkRange.settle(:wait)
          end
        end)

      assert [{:error, message}, {:error, message}] = results
      for name <- ~w(theirs mine wg0 wg1), do: assert(message =~ name)
      assert times == 1
    end

    # Each finds none saved before any of them has saved it.
    test "is saved once by deploys that need it at the same time, and none fails" do
      daemon(%{})
      named("10.60.0.0/16")
      StackDaemon.put_env(:host_routes_ms, 60_000)
      on_exit(&KnownRoutes.forget/0)
      assert {:ok, []} = KnownRoutes.read_since(KnownRoutes.now())

      for _round <- 1..10 do
        Settings.delete(NetworkRange.setting())

        1..20
        |> Enum.map(fn _ ->
          Task.async(fn ->
            Process.put(:docker_client, Homelab.Mocks.DockerClient)
            receive do: (:go -> NetworkRange.settle(:known))
          end)
        end)
        |> Enum.map(fn task ->
          send(task.pid, :go)
          task
        end)
        |> Task.await_many()
        |> Enum.each(&assert(&1 == :ok))

        assert Settings.get(NetworkRange.setting()) == "10.60.0.0/16"
      end
    end

    test "waits while the host's routes cannot be read, and is not refused for it" do
      daemon(%{})
      named("10.60.0.0/16")
      HostRoutesStub.stage(fn -> {:error, :no_helper} end)

      assert {{:error, message}, 0} = logged(&Network.settle_range/0)
      assert message =~ "could not read this host's routes"
      assert NetworkRange.refusal() == nil
      assert NetworkRange.pending?()

      HostRoutesStub.stage("")
      assert :ok = Network.settle_range()
      refute NetworkRange.pending?()
    end
  end

  # Docker chose the addresses of the space's network, from pools of its own that start at
  # 172.16.0.0.
  describe "the default range with the network of an old space in the half for apps" do
    setup do
      %{daemon: daemon(%{"bridge" => "172.16.0.0/24", "homelab_tenant_old" => "172.16.2.0/24"})}
    end

    test "still has networks made in it, and is not to be trusted", ctx do
      assert :ok = NetworkRange.create("homelab_route_1", :apps)
      assert subnets(ctx.daemon)["homelab_route_1"] == "172.16.1.0/26"

      assert {"172.16.0.0/16", why} = NetworkRange.untrusted()
      assert why =~ "homelab_tenant_old (172.16.2.0/24)"
      refute why =~ "bridge"
    end

    test "is to be trusted once the space's network is in the other half, or gone", ctx do
      for other <- [%{"homelab_tenant_old" => "172.16.128.0/24"}, %{}] do
        Agent.update(ctx.daemon, fn _ -> Map.put(other, "bridge", "172.16.0.0/24") end)
        assert NetworkRange.untrusted() == nil
      end
    end

    test "is not to be trusted while Docker does not list its networks" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, :timeout} end)
      assert {"172.16.0.0/16", "HIAB could not read" <> _} = NetworkRange.untrusted()
    end
  end

  describe "renew/1" do
    setup do
      {:ok, _} = Settings.set(NetworkRange.setting(), "10.60.0.0/16")
      :ok
    end

    test "gives a network no app is on addresses in the range" do
      daemon = daemon(%{"homelab_route_1" => "172.16.0.0/26"})
      assert :ok = NetworkRange.renew("homelab_route_1")
      assert subnets(daemon) == %{"homelab_route_1" => "10.60.0.0/26"}
    end

    test "leaves one a container is on, and one that is in the range" do
      networks = %{"homelab_route_1" => "172.16.0.0/26", "homelab_route_2" => "10.60.3.0/26"}
      daemon = daemon(networks, %{"homelab_route_1" => ["the-app"]})

      for name <- ["homelab_route_1", "homelab_route_2", "homelab_route_3"],
          do: assert(:ok = NetworkRange.renew(name))

      assert subnets(daemon) == networks
    end

    test "keeps the one there is when the range has no free block" do
      daemon = daemon(%{"homelab_route_1" => "172.16.0.0/26"})
      HostRoutesStub.stage("10.60.0.0/16 dev wg0")
      assert {:error, "" <> _} = NetworkRange.renew("homelab_route_1")
      assert subnets(daemon) == %{"homelab_route_1" => "172.16.0.0/26"}
    end
  end
end
