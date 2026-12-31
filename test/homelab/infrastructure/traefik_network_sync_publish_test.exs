defmodule Homelab.Infrastructure.TraefikNetworkSyncPublishTest do
  @moduledoc """
  `sync_traefik_networks/0` puts every running routed deployment back on the network
  Traefik reaches it on. A deployment that could not be put back serves nothing
  on its route, so the sync reports it, after attempting every other deployment.
  """

  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Infrastructure

  @moduletag :capture_log

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    # Every route network exists, none is left over, and Traefik joins the ones it is
    # asked to.
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{
           "Id" => "traefik-id",
           "NetworkSettings" => %{"Networks" => %{Infrastructure.internal_network() => %{}}}
         }}

      "/networks/homelab_route_" <> _id, _opts ->
        {:ok, %{"Name" => "a route network"}}

      "/networks?filters=" <> _route_networks, _opts ->
        {:ok, []}
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn "/networks/homelab_route_" <> _connect,
                                               %{"Container" => "traefik-id"},
                                               _opts ->
      {:ok, %{}}
    end)

    stub(Homelab.Mocks.Orchestrator, :get_service, fn id -> {:ok, %{id: id, labels: %{}}} end)

    :ok
  end

  test "returns each running routed deployment that could not join its network" do
    refused = insert(:deployment, status: :running, external_id: "refused-cid")
    joined = insert(:deployment, status: :running, external_id: "joined-cid")
    {refused_net, joined_net} = {"homelab_route_#{refused.id}", "homelab_route_#{joined.id}"}
    refusal = {:publish_failed, "refused-cid", refused_net, {:not_found, %{"message" => "gone"}}}

    Homelab.Mocks.Orchestrator
    |> expect(:publish, 2, fn
      "refused-cid", ^refused_net -> {:error, refusal}
      "joined-cid", ^joined_net -> :ok
    end)

    assert {:error,
            {:traefik_networks_not_synced,
             [{^refused_net, {:deployment_not_published, refused_id, ^refusal}}]}} =
             Infrastructure.sync_traefik_networks()

    assert refused_id == refused.id
  end

  test "is :ok when every running routed deployment is on its network" do
    insert(:deployment, status: :running, external_id: "joined-cid")

    expect(Homelab.Mocks.Orchestrator, :publish, fn "joined-cid", _network -> :ok end)

    assert :ok = Infrastructure.sync_traefik_networks()
  end
end
