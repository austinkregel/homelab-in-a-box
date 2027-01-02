defmodule Homelab.Orchestrators.DockerEngineCommandTest do
  @moduledoc """
  What the Engine's create request says about the entrypoint and the command.

  An absent key and an empty list mean different things to the daemon: with no
  `Entrypoint` it uses the image's own, and with `[]` it runs none. `nil` in the spec
  inherits; `[]` is the operator emptying the field, and has to reach the daemon as `[]`.
  """

  use Homelab.DataCase, async: true

  import Mox

  alias Homelab.Orchestrators.DockerEngine

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    test = self()

    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      "/networks", _opts -> {:ok, []}
      "/networks/" <> _rest, _opts -> {:error, {:not_found, "nope"}}
      _path, _opts -> {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      if String.starts_with?(path, "/containers/create") do
        send(test, {:payload, body})
        {:ok, %{"Id" => "c1"}}
      else
        {:ok, %{}}
      end
    end)

    :ok
  end

  defp spec(overrides) do
    Map.merge(
      %{
        service_name: "homelab_dev_app",
        image: "nginx:1.27",
        user: nil,
        env: %{},
        volumes: [],
        ports: [],
        network: "homelab_tenant_dev",
        bridge_networks: [],
        network_aliases: [],
        labels: %{"homelab.managed" => "true"},
        replicas: 1,
        memory_limit: 536_870_912,
        cpu_limit: 512_000_000,
        gpu: nil,
        tenant_id: "1",
        deployment_id: "1",
        service_mode: false,
        health_check: nil
      },
      overrides
    )
  end

  defp payload_for(overrides) do
    DockerEngine.deploy(spec(overrides))
    assert_received {:payload, payload}
    payload
  end

  test "an emptied entrypoint is sent as an empty list" do
    payload = payload_for(%{entrypoint: [], command: ["nginx", "-g", "daemon off;"]})

    assert Map.fetch(payload, "Entrypoint") == {:ok, []}
    assert payload["Cmd"] == ["nginx", "-g", "daemon off;"]
  end

  test "an emptied command is sent as an empty list" do
    payload = payload_for(%{entrypoint: ["/entrypoint.sh"], command: []})

    assert Map.fetch(payload, "Cmd") == {:ok, []}
    assert payload["Entrypoint"] == ["/entrypoint.sh"]
  end

  test "an inherited entrypoint and command are left out" do
    payload = payload_for(%{entrypoint: nil, command: nil})

    refute Map.has_key?(payload, "Entrypoint")
    refute Map.has_key?(payload, "Cmd")
  end
end
