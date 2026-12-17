defmodule Homelab.Infrastructure.GpuFactsNodesTest do
  @moduledoc """
  `GpuFacts.advertised_kinds/0` answers "which GPU kinds do this swarm's nodes
  advertise?" from `GET /nodes`. A body that is not a list of nodes is an answer it
  could not read, so it is an error naming that body, never "no node advertises a GPU".
  """

  use ExUnit.Case, async: true

  import Mox

  alias Homelab.Deployments.GpuSpec
  alias Homelab.Infrastructure.GpuFacts

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  defp nodes_answer(body) do
    expect(Homelab.Mocks.DockerClient, :get, fn "/nodes", _opts -> body end)
  end

  defp gpu_node(kind) do
    %{
      "ID" => "node-#{kind}",
      "Description" => %{
        "Resources" => %{
          "GenericResources" => [
            %{"DiscreteResourceSpec" => %{"Kind" => kind, "Value" => 1}}
          ]
        }
      }
    }
  end

  describe "advertised_kinds/0" do
    test "reads the kinds every node advertises" do
      nodes_answer({:ok, [gpu_node("NVIDIA-GPU"), gpu_node("AMD-GPU"), %{"ID" => "cpu-only"}]})

      assert {:ok, ["NVIDIA-GPU", "AMD-GPU"]} = GpuFacts.advertised_kinds()
    end

    test "a swarm whose nodes advertise nothing answers an empty list" do
      nodes_answer({:ok, [%{"ID" => "cpu-only"}]})

      assert {:ok, []} = GpuFacts.advertised_kinds()
    end

    test "a body that is not a list of nodes is a named error, not an empty swarm" do
      body = %{"message" => "page not found"}
      nodes_answer({:ok, body})

      assert {:error, {:unexpected_nodes_body, ^body}} = GpuFacts.advertised_kinds()
    end

    test "a list holding something that is not a node is a named error" do
      body = [gpu_node("NVIDIA-GPU"), "not-a-node"]
      nodes_answer({:ok, body})

      assert {:error, {:unexpected_nodes_body, ^body}} = GpuFacts.advertised_kinds()
    end

    test "a failed read passes the daemon's reason through" do
      nodes_answer({:error, {:connection_error, :econnrefused}})

      assert {:error, {:connection_error, :econnrefused}} = GpuFacts.advertised_kinds()
    end
  end

  describe "preflight_swarm/1 on an unreadable /nodes body" do
    test "refuses with the check's failure, not with \"no node advertises a GPU\"" do
      body = %{"message" => "page not found"}
      nodes_answer({:ok, body})

      gpu = GpuSpec.parse(%{"gpu" => %{"vendor" => "nvidia"}})

      assert {:error, {:gpu_check_failed, {:unexpected_nodes_body, ^body}}} =
               GpuFacts.preflight_swarm(gpu)
    end
  end
end
