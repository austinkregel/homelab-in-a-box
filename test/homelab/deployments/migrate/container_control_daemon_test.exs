defmodule Homelab.Deployments.Migrate.ContainerControlDaemonTest do
  @moduledoc """
  `ContainerControl` against a real daemon (`:integration`; see
  `Homelab.SwarmTestDaemon`): the quiesce step reads and clears a container's restart
  policy, and stops and starts it, through these calls.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  alias Homelab.Deployments.Migrate.ContainerControl
  alias Homelab.Docker.Client
  alias Homelab.SwarmTestDaemon

  @image "alpine:3"

  setup do
    SwarmTestDaemon.use!()
    SwarmTestDaemon.pull!(@image)

    name = "hiabtest-control-#{System.unique_integer([:positive])}"

    SwarmTestDaemon.create_container!(name, %{
      "Image" => @image,
      "Labels" => %{"homelab.test" => "true"},
      "Cmd" => ["sh", "-c", "trap 'exit 0' TERM; sleep 100000 & wait"],
      "HostConfig" => %{"RestartPolicy" => %{"Name" => "unless-stopped"}}
    })

    %{name: name}
  end

  defp running?(name) do
    assert {:ok, %{"State" => %{"Running" => running}}} = Client.get("/containers/#{name}/json")
    running
  end

  describe "restart_policy/1 and set_restart_policy/2" do
    test "read the policy the container was created with, and change it in place", %{
      name: name
    } do
      assert {:ok, "unless-stopped"} = ContainerControl.restart_policy(name)

      assert :ok = ContainerControl.set_restart_policy(name, "no")
      assert {:ok, "no"} = ContainerControl.restart_policy(name)
    end

    test "report a container that does not exist" do
      missing = "hiabtest-missing-#{System.unique_integer([:positive])}"

      assert {:error, {:not_found, _}} = ContainerControl.restart_policy(missing)
      assert {:error, {:not_found, _}} = ContainerControl.set_restart_policy(missing, "no")
    end
  end

  describe "stop/2 and start/1" do
    test "stop and start the container, and are :ok when it is already in that state", %{
      name: name
    } do
      assert :ok = ContainerControl.start(name)
      assert running?(name)
      # The daemon answers 304 to a start of a running container.
      assert :ok = ContainerControl.start(name)
      assert running?(name)

      assert :ok = ContainerControl.stop(name, 5)
      refute running?(name)
      # And 304 to a stop of a stopped one.
      assert :ok = ContainerControl.stop(name, 5)
      refute running?(name)

      assert :ok = ContainerControl.start(name)
      assert running?(name)
    end

    test "report a container that does not exist" do
      missing = "hiabtest-missing-#{System.unique_integer([:positive])}"

      assert {:error, {:not_found, _}} = ContainerControl.stop(missing, 1)
      assert {:error, {:not_found, _}} = ContainerControl.start(missing)
    end
  end
end
