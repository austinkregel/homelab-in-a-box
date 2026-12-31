defmodule Homelab.Orchestrators.DockerSwarmSetAsideTest do
  @moduledoc """
  How a release keeps the previous version of a Swarm service at hand: Swarm holds the spec
  the last update replaced, and the record says which spec that has to be.
  """
  use ExUnit.Case, async: false

  import Mox

  @moduletag :capture_log

  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.SwarmDouble

  @digest "sha256:1111111111111111111111111111111111111111111111111111111111111111"
  @created_at "2026-12-17T19:49:50.25Z"
  @started_at "2026-12-17T19:49:49.5Z"

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    on_exit(fn -> Application.delete_env(:homelab, :await_health_interval_ms) end)
    :ok
  end

  defp service(image, previous \\ nil) do
    service = %{"ID" => "svc1", "Version" => %{"Index" => 7}, "Spec" => stored(image)}
    if previous, do: Map.put(service, "PreviousSpec", stored(previous)), else: service
  end

  defp stored(image) do
    %{
      "Name" => "myapp",
      "TaskTemplate" => %{
        "ContainerSpec" => %{"Image" => image, "Env" => ["PASSWORD=kept-out-of-the-record"]}
      }
    }
  end

  defp swarm(service, state \\ "completed") do
    running = SwarmDouble.task("t1", "running", "running", @created_at)

    SwarmDouble.start(
      service: service,
      tasks: [running],
      networks: :any,
      frames: [
        SwarmDouble.frame(%{"State" => state, "StartedAt" => @started_at}, [running], ["t1"])
      ]
    )
  end

  defp record(image) do
    swarm(service(image))
    {:ok, record} = DockerSwarm.set_aside_record("svc1")
    record
  end

  defp spec(record) do
    %{
      service_name: "myapp",
      image: "app:2",
      network: "net",
      env: %{},
      labels: %{},
      memory_limit: 0,
      cpu_limit: 0,
      volumes: [],
      ports: [],
      replicas: 1,
      set_aside: record
    }
  end

  test "the record names the spec without holding anything of it" do
    record = record("app:1@#{@digest}")

    assert %{"id" => "svc1", "name" => "myapp", "spec_sha256" => digest} = record
    assert map_size(record) == 3
    assert digest =~ ~r/^[0-9a-f]{64}$/
    refute record("app:2")["spec_sha256"] == digest
  end

  describe "a deploy of a service set aside" do
    test "posts its update" do
      record = record("app:1")
      swarm = swarm(service("app:1"))

      assert DockerSwarm.deploy(spec(record)) == {:ok, "svc1"}
      assert length(SwarmDouble.posted(swarm)) == 1
    end

    # The status below is of the update a killed HIAB posted.
    test "run again after a crash waits for the update already posted, and posts none" do
      record = record("app:1")

      swarm =
        "app:2"
        |> service("app:1")
        |> Map.put("UpdateStatus", %{"State" => "completed", "StartedAt" => @started_at})
        |> swarm()

      assert DockerSwarm.deploy(spec(record)) == {:ok, "svc1"}
      assert SwarmDouble.posted(swarm) == []
    end

    test "refuses a service somebody else has changed" do
      record = record("app:1")
      swarm = swarm(service("app:3", "app:2"))

      assert DockerSwarm.deploy(spec(record)) ==
               {:error, {:service_changed_since_set_aside, "svc1"}}

      assert SwarmDouble.posted(swarm) == []
    end
  end

  describe "bringing the previous version back" do
    test "rolls the service back to the spec the record names" do
      record = record("app:1")
      swarm = swarm(service("app:2", "app:1"), "rollback_completed")

      assert DockerSwarm.reinstate(record) == :ok
      assert [path] = SwarmDouble.posted_paths(swarm)
      assert path =~ "rollback=previous"
    end

    test "does nothing when the service still runs it" do
      record = record("app:1")
      swarm = swarm(service("app:1", "app:0"))

      assert DockerSwarm.reinstate(record) == :ok
      assert SwarmDouble.posted(swarm) == []
    end

    test "fails rather than put back any other spec" do
      record = record("app:1")
      swarm = swarm(service("app:3", "app:2"))

      assert DockerSwarm.reinstate(record) ==
               {:error, {:not_reinstated, "svc1", :previous_spec_gone}}

      assert SwarmDouble.posted(swarm) == []
    end
  end

  describe "the image a service runs" do
    test "is the digest it is pinned to" do
      swarm(service("app:1@#{@digest}"))

      assert DockerSwarm.running_image("svc1", "app:1") == {:ok, "app:1@#{@digest}"}
      assert DockerSwarm.running_image("svc1", "app:2") == :other_image
    end

    test "is the one the host holds, for a service that names a tag alone" do
      swarm(service("homelab-built/app:1"))
      stub_image("homelab-built/app:1", {:ok, %{"Id" => @digest}})
      assert DockerSwarm.running_image("svc1", "homelab-built/app:1") == {:ok, @digest}

      swarm(service("app:1"))
      stub_image("app:1", {:error, {:not_found, %{}}})
      assert DockerSwarm.running_image("svc1", "app:1") == :other_image
    end
  end

  defp stub_image(image, answer) do
    path = "/images/#{URI.encode(image, &URI.char_unreserved?/1)}/json"
    service = {:ok, service(image)}

    stub(Homelab.Mocks.DockerClient, :get, fn
      ^path, _opts -> answer
      "/services/svc1", _opts -> service
    end)
  end
end
