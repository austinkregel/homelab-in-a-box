defmodule Homelab.Orchestrators.DockerSwarmPinnedImageDaemonTest do
  @moduledoc """
  A release's Swarm deploy runs the image its pull step pulled, against a real Swarm
  manager (`:integration`; see `Homelab.SwarmTestDaemon`).

  A registry on the manager serves a tag; the pull resolves it; the tag is then pushed
  again with another image, as a registry can change between a release's pull and its
  deploy. The service still runs the image that was pulled: the deploy posts it pinned
  to the pulled digest, and a node pulls a pinned reference by that digest (moby
  daemon/cluster/executor/container/adapter.go, pullImage).
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag timeout: 180_000

  alias Homelab.Docker.{Client, Image}
  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.SwarmTestDaemon

  @first "alpine:3"
  @second "busybox:1.36"

  setup do
    # The `on_exit` cleanups run in a process of their own.
    SwarmTestDaemon.use!(global: true)
    name = "hiabtest#{System.unique_integer([:positive])}"
    port = 15_000 + rem(System.unique_integer([:positive]), 10_000)

    Enum.each([@first, @second, "registry:2"], &SwarmTestDaemon.pull!/1)
    registry!(name, port)
    %{name: name, repo: "localhost:#{port}/#{name}"}
  end

  defp registry!(name, port) do
    registry =
      SwarmTestDaemon.create_container!("#{name}-registry", %{
        "Image" => "registry:2",
        "ExposedPorts" => %{"5000/tcp" => %{}},
        "HostConfig" => %{"PortBindings" => %{"5000/tcp" => [%{"HostPort" => "#{port}"}]}}
      })

    assert {:ok, _} = Client.post("/containers/#{registry}/start")

    # Returns once the registry answers on the manager's own network.
    probe =
      SwarmTestDaemon.create_container!("#{name}-probe", %{
        "Image" => @first,
        "Cmd" => [
          "sh",
          "-c",
          "until wget -q -O- http://localhost:#{port}/v2/; do sleep 0.2; done"
        ],
        "HostConfig" => %{"NetworkMode" => "host"}
      })

    assert {:ok, _} = Client.post("/containers/#{probe}/start")
    assert {:ok, %{"StatusCode" => 0}} = Client.post("/containers/#{probe}/wait")
  end

  # `repo:1` in the registry, and on the manager, is now `image`.
  defp push!(image, repo) do
    assert {:ok, _} = Client.post("/images/#{image}/tag?repo=#{repo}&tag=1")
    assert :ok = Client.push("#{repo}:1", headers: [{"x-registry-auth", "e30="}])
  end

  # The id of the container the service's first task started.
  defp await_event!(events) do
    receive do
      message ->
        case Req.parse_message(events, message) do
          {:ok, [data: data]} when data != "" -> data |> String.split("\n") |> hd() |> started()
          {:ok, _} -> await_event!(events)
          :unknown -> await_event!(events)
          {:error, reason} -> flunk("the daemon's event stream failed: #{inspect(reason)}")
        end
    after
      60_000 -> flunk("the daemon started no container for the service within 60s")
    end
  end

  defp started(line) do
    assert %{"Action" => "start", "id" => container} = Jason.decode!(line)
    container
  end

  defp spec(name, image) do
    %{
      service_name: name,
      image: image,
      image_source: :registry,
      env: %{},
      command: ["sleep", "100000"],
      volumes: [],
      network: "#{name}_net",
      ports: [],
      labels: %{"homelab.managed" => "true", "homelab.deployment_id" => name},
      replicas: 1,
      memory_limit: 0,
      cpu_limit: 0
    }
  end

  test "the service runs the image the release pulled, though the tag moved since",
       %{name: name, repo: repo} do
    image = "#{repo}:1"
    {:ok, first_id} = Image.id(@first)
    {:ok, second_id} = Image.id(@second)

    push!(@first, repo)
    assert {:ok, _} = Client.delete("/images/#{URI.encode(image)}")

    assert {:ok, pulled} = DockerSwarm.pull(spec(name, image))
    assert pulled =~ ~r/^#{Regex.escape(image)}@sha256:[0-9a-f]{64}$/

    push!(@second, repo)

    assert {:ok, events} =
             Client.stream_events(%{
               "type" => ["container"],
               "event" => ["start"],
               "label" => ["com.docker.swarm.service.name=#{name}"]
             })

    assert {:ok, id} = DockerSwarm.deploy(Map.put(spec(name, image), :image_id, pulled))
    on_exit(fn -> :ok = DockerSwarm.undeploy(id) end)

    container = await_event!(events)
    Req.cancel_async_response(events)

    assert {:ok, %{"Spec" => %{"TaskTemplate" => %{"ContainerSpec" => %{"Image" => ^pulled}}}}} =
             Client.get("/services/#{id}")

    assert {:ok, %{image: ^image}} = DockerSwarm.get_service(id)

    assert {:ok, %{"Image" => running}} = Client.get("/containers/#{container}/json")
    assert {running, running == second_id} == {first_id, false}
  end
end
