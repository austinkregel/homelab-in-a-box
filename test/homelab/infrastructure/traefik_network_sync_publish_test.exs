defmodule Homelab.Infrastructure.TraefikNetworkSyncPublishTest do
  @moduledoc """
  `sync_traefik_networks/0` puts every running routed deployment back on the ingress
  network Traefik reaches it on. A deployment that could not be put back serves nothing
  on its route, so the sync reports it, after attempting every other deployment.
  """

  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Infrastructure
  alias Homelab.Test.DeployedLabels

  @moduletag :capture_log

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    # Traefik on the ingress network only: no TCP route asks for a tenant network.
    stub(Homelab.Mocks.DockerClient, :get, fn "/containers/homelab-traefik/json", _opts ->
      {:ok,
       %{
         "Id" => "traefik-id",
         "NetworkSettings" => %{"Networks" => %{Infrastructure.internal_network() => %{}}}
       }}
    end)

    :ok
  end

  test "returns each running routed deployment that could not join the ingress network" do
    ingress = Infrastructure.internal_network()
    refused = insert(:deployment, status: :running, external_id: "refused-cid")
    joined = insert(:deployment, status: :running, external_id: "joined-cid")
    refusal = {:publish_failed, "refused-cid", ingress, {:not_found, %{"message" => "gone"}}}
    containers = Map.new([refused, joined], &{&1.external_id, DeployedLabels.of(&1)})

    Homelab.Mocks.Orchestrator
    |> stub(:get_service, fn id -> {:ok, %{labels: Map.fetch!(containers, id)}} end)
    |> expect(:publish, 2, fn
      "refused-cid", ^ingress -> {:error, refusal}
      "joined-cid", ^ingress -> :ok
    end)

    assert {:error,
            {:traefik_networks_not_synced,
             [{^ingress, {:deployment_not_published, refused_id, ^refusal}}]}} =
             Infrastructure.sync_traefik_networks()

    assert refused_id == refused.id
    assert joined.id != refused.id
  end

  test "is :ok when every running routed deployment is on the ingress network" do
    joined = insert(:deployment, status: :running, external_id: "joined-cid")
    labels = DeployedLabels.of(joined)

    Homelab.Mocks.Orchestrator
    |> stub(:get_service, fn "joined-cid" -> {:ok, %{labels: labels}} end)
    |> expect(:publish, fn "joined-cid", _ingress -> :ok end)

    assert :ok = Infrastructure.sync_traefik_networks()
  end
end
