defmodule Homelab.SelfContainerTest do
  # async: false: the container id is read from $HOSTNAME.
  use ExUnit.Case, async: false

  import Mox

  alias Homelab.Mocks.DockerClient
  alias Homelab.SelfContainer

  @id "a1b2c3d4e5f6"

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    previous = System.get_env("HOSTNAME")
    System.put_env("HOSTNAME", @id)

    on_exit(fn ->
      if previous, do: System.put_env("HOSTNAME", previous), else: System.delete_env("HOSTNAME")
    end)
  end

  defp on(networks) do
    stub(DockerClient, :get, fn "/containers/#{@id}/json", _ ->
      {:ok, %{"NetworkSettings" => %{"Networks" => Map.new(networks, &{&1, %{}})}}}
    end)
  end

  test "joins a network HIAB is not on" do
    on(["homelab-iab-internal"])

    expect(DockerClient, :post, fn "/networks/stack/connect", %{"Container" => @id}, _ ->
      {:ok, ""}
    end)

    assert SelfContainer.join("stack") == :ok
  end

  test "asks for nothing when HIAB is on it already" do
    on(["homelab-iab-internal", "stack"])
    assert SelfContainer.join("stack") == :ok
  end

  test "a refused join is an error that says which network" do
    on([])
    stub(DockerClient, :post, fn _, _, _ -> {:error, {:http_error, 500, "no"}} end)

    assert SelfContainer.join("stack") ==
             {:error, {:network_not_joined, "stack", {:http_error, 500, "no"}}}
  end

  test "is an error outside a container" do
    System.put_env("HOSTNAME", "workstation.local")
    assert SelfContainer.join("stack") == {:error, :not_in_a_container}
  end
end
