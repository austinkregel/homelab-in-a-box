defmodule Homelab.Docker.NetworkTest do
  use ExUnit.Case, async: true

  import Mox

  alias Homelab.Docker.Network

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  defp stub_info(swarm) do
    stub(Homelab.Mocks.DockerClient, :get, fn "/info", _opts -> {:ok, %{"Swarm" => swarm}} end)
  end

  describe "swarm_manager/0" do
    test "a manager can drive swarm" do
      stub_info(%{"LocalNodeState" => "active", "ControlAvailable" => true})
      assert Network.swarm_manager() == {:ok, true}
    end

    # THE distinction. A worker reports LocalNodeState "active" -- it IS in the swarm --
    # but the control plane lives on the managers, so /services/create, /swarm and
    # overlay-network creation all answer "This node is not a swarm manager". Keying the
    # orchestrator off membership rather than manager-ness would pick DockerSwarm on a
    # worker and then fail every single deploy.
    test "a WORKER is in the swarm but cannot drive it" do
      stub_info(%{"LocalNodeState" => "active", "ControlAvailable" => false})

      assert Network.swarm_manager() == {:ok, false}, "it has no control plane"
    end

    test "a daemon outside a swarm is not a manager" do
      stub_info(%{"LocalNodeState" => "inactive"})

      assert Network.swarm_manager() == {:ok, false}
    end

    # "Not a manager" is an answer; a daemon that did not answer has not given one.
    test "an unreachable daemon is an error, not a non-manager" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/info", _opts ->
        {:error, {:connection_error, :closed}}
      end)

      assert Network.swarm_manager() == {:error, {:connection_error, :closed}}
    end
  end

  describe "attrs/0" do
    test "a manager gets an attachable overlay" do
      stub_info(%{"LocalNodeState" => "active", "ControlAvailable" => true})
      assert {:ok, %{"Driver" => "overlay", "Attachable" => true}} = Network.attrs()
    end

    # Creating an overlay is a control-plane call, so a worker cannot make one. The
    # network driver has to agree with the orchestrator choice: a node running plain
    # containers needs plain bridges.
    test "a worker gets a bridge, because it cannot create an overlay" do
      stub_info(%{"LocalNodeState" => "active", "ControlAvailable" => false})
      assert {:ok, %{"Driver" => "bridge"}} = Network.attrs()
    end

    test "a non-swarm daemon gets a bridge" do
      stub_info(%{"LocalNodeState" => "inactive"})
      assert {:ok, %{"Driver" => "bridge"}} = Network.attrs()
    end
  end

  # Two apps deployed into a new space at once both find its network missing, and the
  # daemon refuses the second create.
  describe "a network someone else created first" do
    defp stub_refused_create(answer_after_create) do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

        "/networks/app_net", _opts ->
          if Process.get(:create_refused),
            do: answer_after_create,
            else: {:error, {:not_found, %{}}}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/create", _body, _opts ->
        Process.put(:create_refused, true)
        {:error, {:conflict, %{"message" => "network with name app_net already exists"}}}
      end)
    end

    for fun <- [:ensure, :ensure_for_workload] do
      test "#{fun}/1 uses it" do
        stub_refused_create({:ok, %{"Name" => "app_net", "Driver" => "bridge"}})
        assert apply(Network, unquote(fun), ["app_net"]) == :ok
      end

      test "#{fun}/1 fails when it is not there after all" do
        stub_refused_create({:error, {:not_found, %{}}})

        assert {:error, {:network_create_failed, {:conflict, _}}} =
                 apply(Network, unquote(fun), ["app_net"])
      end
    end
  end

  describe "workloads_on/1" do
    defp stub_daemon(services) do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/json?all=true&filters=" <> filters, _opts ->
          assert Jason.decode!(URI.decode_www_form(filters)) == %{"network" => ["app_net"]}
          {:ok, [%{"Id" => "c1", "Names" => ["/one"]}]}

        "/services", _opts ->
          services

        "/networks/app_net", _opts ->
          {:ok, %{"Id" => "net-id", "Name" => "app_net"}}
      end)
    end

    defp service(id, target) do
      %{"ID" => id, "Spec" => %{"TaskTemplate" => %{"Networks" => [%{"Target" => target}]}}}
    end

    test "are its containers, and the services whose spec names it by id or by name" do
      stub_daemon(
        {:ok,
         [
           service("by-id", "net-id"),
           service("by-name", "app_net"),
           service("elsewhere", "other-id"),
           %{"ID" => "none", "Spec" => %{"TaskTemplate" => %{}}}
         ]}
      )

      assert Network.workloads_on("app_net") == {:ok, MapSet.new(~w(c1 by-id by-name))}
    end

    test "are its containers alone on a daemon that is no Swarm manager" do
      stub_daemon({:error, {:http_error, 503, %{"message" => "not a swarm manager"}}})
      assert Network.workloads_on("app_net") == {:ok, MapSet.new(["c1"])}
    end

    test "are unknown when the daemon does not list its services" do
      stub_daemon({:error, :timeout})
      assert Network.workloads_on("app_net") == {:error, {:services_unlisted, :timeout}}
    end
  end

  # Docker's built-in networks are neither creatable nor removable. `host` in particular
  # is named by every host-network workload, and its driver ("host") never matches the
  # bridge/overlay this daemon wants — which lands squarely in the driver-mismatch path.
  # That path REMOVES the network before recreating it, so without the short-circuit a
  # single host-network deploy would try to tear out the daemon's own host network.
  describe "predefined networks" do
    for name <- ~w(host none bridge) do
      test "ensure_for_workload/1 short-circuits #{name} without touching the daemon" do
        stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
          flunk("must not inspect a predefined network: #{path}")
        end)

        stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
          flunk("must not create a predefined network: #{path}")
        end)

        stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
          flunk("must not remove a predefined network: #{path}")
        end)

        assert :ok = Network.ensure_for_workload(unquote(name))
        assert :ok = Network.ensure(unquote(name))
      end
    end
  end
end
