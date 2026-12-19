defmodule Homelab.Infrastructure.TraefikNetworkAttachDaemonTest do
  @moduledoc """
  Moving Traefik onto and off networks against a real Swarm manager (`:integration`; see
  `Homelab.SwarmTestDaemon`). Never point it at a daemon that runs anything else: the
  tests create and remove `homelab-traefik` and the networks named below on it.

  An `alpine` container named `homelab-traefik` stands in for Traefik: only its name and
  its networks are read.

  A Swarm manager refuses a running container's connect to a missing network with 500
  "Could not attach to network …: rpc error: code = NotFound desc = network … not found";
  a daemon outside Swarm refuses it with 404 "network … not found".
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 300_000

  alias Homelab.Docker.Client
  alias Homelab.Infrastructure
  alias Homelab.SwarmTestDaemon

  @net "homelab_tenant_attachtest"
  @missing "homelab_tenant_nosuchnet"

  setup do
    SwarmTestDaemon.use!()
    url = System.fetch_env!("HOMELAB_TEST_DOCKER_URL")

    on_exit(fn ->
      {:ok, %Req.Response{status: status}} =
        Req.delete("#{url}/containers/homelab-traefik", params: [force: true], retry: false)

      assert status in [204, 404]

      for network <- [@net, Infrastructure.internal_network()] do
        {:ok, %Req.Response{status: status}} =
          Req.delete("#{url}/networks/#{network}", retry: false)

        assert status in [204, 404]
      end
    end)

    assert :ok = Client.post_stream("/images/create?fromImage=alpine:3")
    assert :ok = Infrastructure.ensure_internal_network()
    assert {:ok, _} = Client.post("/networks/create", %{"Name" => @net})

    assert {:ok, %{"Id" => id}} =
             Client.post("/containers/create?name=homelab-traefik", %{
               "Image" => "alpine:3",
               "Cmd" => ["sleep", "3600"],
               "HostConfig" => %{"NetworkMode" => Infrastructure.internal_network()}
             })

    assert {:ok, _} = Client.post("/containers/#{id}/start")
    :ok
  end

  test "Traefik joins a network, and joining again is still success" do
    assert :ok = Infrastructure.connect_traefik_to_network(@net)
    assert @net in Infrastructure.traefik_networks()

    assert :ok = Infrastructure.connect_traefik_to_network(@net)
  end

  test "a network that does not exist is not joined, and says so" do
    assert {:error,
            {:traefik_not_connected, @missing, {:http_error, 500, %{"message" => message}}}} =
             Infrastructure.connect_traefik_to_network(@missing)

    assert message =~ "network #{@missing} not found"

    refute @missing in Infrastructure.traefik_networks()
  end

  test "Traefik leaves a network, and leaving again is still success" do
    assert :ok = Infrastructure.connect_traefik_to_network(@net)

    assert :ok = Infrastructure.disconnect_traefik_from_network(@net)
    refute @net in Infrastructure.traefik_networks()

    assert :ok = Infrastructure.disconnect_traefik_from_network(@net)
  end
end
