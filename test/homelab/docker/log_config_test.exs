defmodule Homelab.Docker.LogConfigTest do
  use ExUnit.Case, async: true

  import Mox

  alias Homelab.Docker.LogConfig
  alias Homelab.Mocks.DockerClient
  alias Homelab.Orchestrators.{DockerEngine, DockerSwarm}

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    :ok
  end

  @labels ["homelab.tenant", "homelab.app"]
  @joined "homelab.tenant,homelab.app"

  defp default_driver(driver),
    do: stub(DockerClient, :get, fn "/info", _ -> {:ok, %{"LoggingDriver" => driver}} end)

  test "a spec without log labels keeps the daemon's default" do
    assert LogConfig.put(%{}) == {:ok, %{log_config: nil}}
    assert {:ok, %{log_config: nil}} = LogConfig.put(%{log_labels: []})
  end

  test "on a json-file daemon only the labels are set, so its own limits apply" do
    default_driver("json-file")

    assert {:ok, %{log_config: config}} = LogConfig.put(%{log_labels: @labels})
    assert config == %{driver: "json-file", options: %{"labels" => @joined}}
  end

  test "on a daemon with another default, the log does not grow without a limit" do
    default_driver("local")

    assert {:ok, %{log_config: config}} = LogConfig.put(%{log_labels: @labels})
    assert config.driver == "json-file"
    assert config.options == %{"labels" => @joined, "max-size" => "20m", "max-file" => "5"}
  end

  test "a daemon that does not answer is an error" do
    stub(DockerClient, :get, fn "/info", _ -> {:error, :econnrefused} end)

    assert LogConfig.put(%{log_labels: @labels}) ==
             {:error, {:logging_driver_unknown, :econnrefused}}
  end

  describe "deploying" do
    setup do
      test_pid = self()

      stub(DockerClient, :get, fn
        "/info", _ ->
          {:ok, %{"LoggingDriver" => "json-file", "Swarm" => %{"LocalNodeState" => "inactive"}}}

        "/containers/json" <> _, _ ->
          {:ok, []}

        "/images/" <> _, _ ->
          {:ok, %{"Id" => "sha256:image", "RepoDigests" => []}}

        _, _ ->
          {:ok, %{}}
      end)

      stub(DockerClient, :post_stream, fn _, _ -> :ok end)

      stub(DockerClient, :post, fn path, body, _ ->
        send(test_pid, {:posted, path, body})
        {:ok, %{"Id" => "new", "ID" => "new"}}
      end)

      spec = %{
        service_name: "app",
        image: "homelab-built/app:1",
        network: "net",
        env: %{},
        labels: %{},
        memory_limit: 0,
        cpu_limit: 0,
        replicas: 1,
        volumes: [],
        ports: []
      }

      %{spec: spec, labelled: Map.put(spec, :log_labels, @labels)}
    end

    test "on Docker Engine puts the labels on the log lines", %{spec: spec, labelled: labelled} do
      assert {:ok, "new"} = DockerEngine.deploy(spec)
      assert_received {:posted, "/containers/create" <> _, %{"HostConfig" => host}}
      refute Map.has_key?(host, "LogConfig")

      assert {:ok, "new"} = DockerEngine.deploy(labelled)
      assert_received {:posted, "/containers/create" <> _, %{"HostConfig" => host}}
      assert host["LogConfig"] == %{"Type" => "json-file", "Config" => %{"labels" => @joined}}
    end

    test "on Docker Swarm puts the labels on the log lines", %{spec: spec, labelled: labelled} do
      assert {:ok, "new"} = DockerSwarm.deploy(spec)
      assert_received {:posted, "/services/create", %{"TaskTemplate" => task}}
      refute Map.has_key?(task, "LogDriver")

      assert {:ok, "new"} = DockerSwarm.deploy(labelled)
      assert_received {:posted, "/services/create", %{"TaskTemplate" => task}}
      assert task["LogDriver"] == %{"Name" => "json-file", "Options" => %{"labels" => @joined}}
    end
  end
end
