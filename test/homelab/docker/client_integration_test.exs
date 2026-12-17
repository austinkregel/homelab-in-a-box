defmodule Homelab.Docker.ClientIntegrationTest do
  @moduledoc """
  The Engine API client against a real daemon (`:integration`; see
  `Homelab.SwarmTestDaemon`).
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  alias Homelab.Docker.Client
  alias Homelab.SwarmTestDaemon

  @image "alpine:3"

  setup do
    SwarmTestDaemon.use!()
  end

  describe "container lifecycle" do
    test "create, inspect, start and remove a container" do
      SwarmTestDaemon.pull!(@image)
      name = "hiabtest-client-#{System.unique_integer([:positive])}"

      id =
        SwarmTestDaemon.create_container!(name, %{
          "Image" => @image,
          "Labels" => %{"homelab.test" => "true"},
          "Cmd" => ["sleep", "30"]
        })

      assert {:ok, %{"Id" => ^id, "State" => %{"Running" => false}}} =
               Client.get("/containers/#{name}/json")

      # The daemon answers the start request once the container's process is running.
      assert {:ok, _} = Client.post("/containers/#{name}/start")
      assert {:ok, %{"State" => %{"Running" => true}}} = Client.get("/containers/#{name}/json")

      assert {:ok, _} = Client.delete("/containers/#{name}?force=true")
      assert {:error, {:not_found, _}} = Client.get("/containers/#{name}/json")
    end
  end

  describe "Docker info" do
    test "gets Docker daemon info" do
      assert {:ok, %{"ID" => id, "Containers" => containers}} = Client.get("/info")
      assert is_binary(id) and id != ""
      assert is_integer(containers)
    end
  end
end
