defmodule Homelab.Docker.ContainerReplaceRecoveredRunningDaemonTest do
  @moduledoc """
  A container put back by `ContainerReplace.recover_interrupted/2` runs again if it was
  running when it was set aside, whether or not the replace that follows goes ahead.
  Against a real daemon (`:integration`): the one at `HOMELAB_TEST_DOCKER_URL`, a
  throwaway `docker:27-dind` whose port is published on 127.0.0.1. Never point it at a
  daemon that runs anything else: the tests create and remove `hiab-recovered-running`
  containers and a `hiab-recovered-running-net` network on it.

  The replace is interrupted for real: the process exits once the previous container
  has been renamed aside, so recovery works from the record the replace left.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 300_000

  import Ecto.Query, only: [from: 2]

  alias Homelab.Docker.{Client, ContainerReplace, Image, ReqClient, SetAsideContainer}
  alias Homelab.Orchestrators.DockerEngine

  @image "alpine:3"
  @name "hiab-recovered-running"
  @network "hiab-recovered-running-net"
  @deployment "recovered-running"
  @owner {"homelab.deployment_id", @deployment}
  @always %{"Name" => "always", "MaximumRetryCount" => 0}

  setup do
    url =
      System.get_env("HOMELAB_TEST_DOCKER_URL") ||
        raise "the :integration tests need HOMELAB_TEST_DOCKER_URL, the TCP URL of a " <>
                "throwaway daemon"

    Application.put_env(:homelab, ReqClient, base_url: url)
    Process.put(:docker_client, ReqClient)
    Application.put_env(:homelab, :await_health_interval_ms, 200)

    on_exit(fn ->
      for name <- [@name, ContainerReplace.previous_name(@name)] do
        {:ok, %Req.Response{status: status}} =
          Req.delete("#{url}/containers/#{name}", params: [force: true], retry: false)

        assert status in [204, 404]
      end

      {:ok, %Req.Response{status: status}} =
        Req.delete("#{url}/networks/#{@network}", retry: false)

      assert status in [204, 404]

      Application.delete_env(:homelab, ReqClient)
      Application.delete_env(:homelab, :await_health_interval_ms)
      ReqClient.reset_api_version_cache()
    end)

    assert :ok = Client.post_stream("/images/create?fromImage=#{@image}")
    {:ok, image_id} = Image.id(@image)
    %{image_id: image_id}
  end

  describe "a replace interrupted after the set-aside, then one that fails before it replaces" do
    test "at the create leaves the previous container running with its policy" do
      old = running_container!()
      interrupt_replace!()

      assert {:error, {:not_found, %{"message" => "No such image: " <> _}}} =
               ContainerReplace.put(@name, @owner, create_missing_image(), &start/1)

      assert_running_with_policy(old)
      assert [] = records()
    end

    test "through DockerEngine.deploy/1, at the create, leaves the previous container running",
         %{image_id: image_id} do
      assert {:ok, old} = DockerEngine.deploy(spec(image_id))
      interrupt_replace!()

      unusable_mount = [
        %{type: "bind", source: "/hiab-recovered-running-absent", target: "/data"}
      ]

      assert {:error, {:http_error, 400, %{"message" => "invalid mount config" <> _}}} =
               DockerEngine.deploy(%{spec(image_id) | volumes: unusable_mount})

      assert_running_with_policy(old)
    end
  end

  test "a previous container that was stopped when it was set aside is put back stopped" do
    old = container!()
    interrupt_replace!()

    assert :ok = ContainerReplace.recover_interrupted(@name, @owner)

    assert {:ok,
            %{
              "Id" => ^old,
              "State" => %{"Running" => false},
              "HostConfig" => %{"RestartPolicy" => @always}
            }} = Client.get("/containers/#{@name}/json")

    assert [] = records()
  end

  test "a previous container that cannot be started again is an error, and keeps its record" do
    assert {:ok, _} = Client.post("/networks/create", %{"Name" => @network})
    old = running_container!(%{"NetworkMode" => @network})
    interrupt_replace!()

    # A stopped container holds no endpoint, so the daemon removes its network; the
    # container then cannot start.
    assert {:ok, _} = Client.delete("/networks/#{@network}")

    assert {:error,
            {:interrupted_replace_not_recovered, @name, {:previous_not_started, ^old, _reason}}} =
             ContainerReplace.recover_interrupted(@name, @owner)

    assert {:ok, %{"Id" => ^old, "State" => %{"Running" => false}}} =
             Client.get("/containers/#{@name}/json")

    assert [%SetAsideContainer{container_id: ^old, running: true}] = records()
  end

  describe "a record from before the running state was kept" do
    setup do
      old = running_container!()
      interrupt_replace!()

      Repo.update_all(from(s in SetAsideContainer, where: s.container_id == ^old),
        set: [running: nil]
      )

      %{old: old}
    end

    test "is an error naming the container while it is stopped", %{old: old} do
      assert {:error,
              {:interrupted_replace_not_recovered, @name, {:running_state_not_recorded, ^old}}} =
               ContainerReplace.recover_interrupted(@name, @owner)

      assert [%SetAsideContainer{container_id: ^old}] = records()
    end

    test "is put right once the container has been started by hand", %{old: old} do
      assert {:error, _} = ContainerReplace.recover_interrupted(@name, @owner)
      assert {:ok, _} = Client.post("/containers/#{old}/start")

      assert :ok = ContainerReplace.recover_interrupted(@name, @owner)

      assert_running_with_policy(old)
      assert [] = records()
    end
  end

  # The app stops once the previous container is renamed aside, before it creates the
  # replacement.
  defp interrupt_replace! do
    interrupted = fn ->
      case Client.get("/containers/#{@name}/json") do
        {:error, {:not_found, _}} -> exit(:replace_interrupted)
        {:ok, _held} -> create().()
      end
    end

    assert :replace_interrupted =
             catch_exit(ContainerReplace.put(@name, @owner, interrupted, &start/1))

    assert {:ok,
            %{
              "State" => %{"Running" => false},
              "HostConfig" => %{"RestartPolicy" => %{"Name" => "no"}}
            }} =
             Client.get("/containers/#{ContainerReplace.previous_name(@name)}/json")
  end

  defp assert_running_with_policy(old) do
    assert {:ok, %{"Id" => id, "State" => state, "HostConfig" => host_config}} =
             Client.get("/containers/#{@name}/json")

    assert %{id: old, status: "running", restart_policy: @always} ==
             %{id: id, status: state["Status"], restart_policy: host_config["RestartPolicy"]}
  end

  defp running_container!(host_config \\ %{}) do
    id = container!(host_config)
    assert {:ok, _} = Client.post("/containers/#{id}/start")
    id
  end

  defp container!(host_config \\ %{}) do
    assert {:ok, id} = create(host_config).()
    id
  end

  defp create(host_config \\ %{}) do
    fn ->
      ContainerReplace.create_named(@name, %{
        "Image" => @image,
        "Cmd" => ["sleep", "3600"],
        "Labels" => %{elem(@owner, 0) => elem(@owner, 1)},
        "HostConfig" => Map.put(host_config, "RestartPolicy", @always)
      })
    end
  end

  defp create_missing_image do
    fn ->
      ContainerReplace.create_named(@name, %{
        "Image" => "hiab-recovered-running-absent:none",
        "Labels" => %{elem(@owner, 0) => elem(@owner, 1)}
      })
    end
  end

  defp start(id) do
    case Client.post("/containers/#{id}/start") do
      {:ok, _} -> {:ok, id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp records, do: Repo.all(SetAsideContainer)

  defp spec(image_id) do
    %{
      service_name: @name,
      image: @image,
      image_id: image_id,
      command: ["sleep", "3600"],
      env: %{},
      labels: %{"homelab.deployment_id" => @deployment},
      volumes: [],
      ports: [],
      network: @network,
      bridge_networks: [],
      routing_networks: [],
      memory_limit: 0,
      cpu_limit: 0,
      restart_policy: "always"
    }
  end
end
