defmodule Homelab.Infrastructure.TraefikNetworkAttachDaemonTest do
  @moduledoc """
  Moving Traefik onto and off networks against a real daemon (`:integration`): the daemon
  at `HOMELAB_TEST_DOCKER_URL`, a throwaway `docker:27-dind` whose port is published on
  127.0.0.1. Never point it at a daemon that runs anything else: the tests create and
  remove `homelab-traefik` and the networks named below on it.

  An `alpine` container named `homelab-traefik` stands in for Traefik: only its name and
  its networks are read.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 300_000

  alias Homelab.Docker.{Client, ReqClient}
  alias Homelab.Infrastructure

  @net "homelab_tenant_attachtest"
  @missing "homelab_tenant_nosuchnet"

  setup do
    url =
      System.get_env("HOMELAB_TEST_DOCKER_URL") ||
        raise "the :integration tests need HOMELAB_TEST_DOCKER_URL, the TCP URL of a " <>
                "throwaway daemon"

    Application.put_env(:homelab, ReqClient, base_url: url)
    Process.put(:docker_client, ReqClient)

    on_exit(fn ->
      {:ok, %Req.Response{status: status}} =
        Req.delete("#{url}/containers/homelab-traefik", params: [force: true], retry: false)

      assert status in [204, 404]

      for network <- [@net, Infrastructure.internal_network()] do
        {:ok, %Req.Response{status: status}} =
          Req.delete("#{url}/networks/#{network}", retry: false)

        assert status in [204, 404]
      end

      Application.delete_env(:homelab, ReqClient)
      ReqClient.reset_api_version_cache()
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
    assert {:error, {:traefik_not_connected, @missing, {:not_found, _}}} =
             Infrastructure.connect_traefik_to_network(@missing)

    refute @missing in Infrastructure.traefik_networks()
  end

  test "Traefik leaves a network, and leaving again is still success" do
    assert :ok = Infrastructure.connect_traefik_to_network(@net)

    assert :ok = Infrastructure.disconnect_traefik_from_network(@net)
    refute @net in Infrastructure.traefik_networks()

    assert :ok = Infrastructure.disconnect_traefik_from_network(@net)
  end
end
