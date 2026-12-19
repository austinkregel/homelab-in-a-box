defmodule Homelab.Orchestrators.PauseTest do
  @moduledoc """
  What each driver says an app mounts, and how it stops one for a backup and starts it
  again as it was.
  """
  use ExUnit.Case, async: false

  import Mox

  alias Homelab.Mocks.DockerClient
  alias Homelab.Orchestrators.{DockerEngine, DockerSwarm}

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    on_exit(fn -> Application.delete_env(:homelab, :await_health_interval_ms) end)
  end

  # Answers each path as `answers` has it, and tells the test of every POST.
  defp daemon(answers) do
    test = self()
    stub(DockerClient, :get, fn path, _opts -> Map.fetch!(answers, path_only(path)) end)

    stub(DockerClient, :post, fn path, body, _opts ->
      send(test, {:post, path, body})
      Map.get(answers, {:post, path_only(path)}, {:ok, nil})
    end)
  end

  defp path_only(path), do: path |> String.split("?") |> hd()

  describe "the Engine driver" do
    test "lists a container's mounts, a volume by its name" do
      daemon(%{
        "/containers/a/json" =>
          {:ok,
           %{
             "Mounts" => [
               %{
                 "Type" => "volume",
                 "Name" => "data",
                 "Source" => "/var/lib/docker/volumes/data/_data",
                 "Destination" => "/data",
                 "RW" => true
               },
               %{
                 "Type" => "bind",
                 "Source" => "/srv/books",
                 "Destination" => "/books",
                 "RW" => false
               }
             ]
           }}
      })

      assert DockerEngine.mounts("a") ==
               {:ok,
                [
                  %{type: "volume", source: "data", target: "/data", read_only: false},
                  %{type: "bind", source: "/srv/books", target: "/books", read_only: true}
                ]}
    end

    test "stops a running container and starts it again" do
      daemon(%{
        "/containers/a/json" => {:ok, %{"Id" => "a1", "State" => %{"Running" => true}}}
      })

      {:ok, record} = DockerEngine.pause_record("a")
      refute_received {:post, _path, _body}

      assert DockerEngine.pause(record) == :ok
      assert_received {:post, "/containers/a1/stop", _body}
      assert DockerEngine.resume(record) == :ok
      assert_received {:post, "/containers/a1/start", _body}
    end

    test "leaves a stopped container stopped" do
      daemon(%{
        "/containers/a/json" => {:ok, %{"Id" => "a1", "State" => %{"Running" => false}}}
      })

      {:ok, record} = DockerEngine.pause_record("a")
      assert DockerEngine.pause(record) == :ok
      assert DockerEngine.resume(record) == :ok
      refute_received {:post, _path, _body}
    end

    test "says when the container is gone, and when it would not stop" do
      daemon(%{
        "/containers/a/json" => {:error, {:not_found, %{}}},
        {:post, "/containers/a/stop"} => {:error, :timeout},
        {:post, "/containers/a/start"} => {:error, {:not_found, %{}}}
      })

      assert DockerEngine.mounts("a") == {:error, :not_found}
      assert DockerEngine.pause_record("a") == {:error, :not_found}

      record = %{"id" => "a", "running" => true}
      assert DockerEngine.pause(record) == {:error, {:not_paused, "a", :timeout}}
      assert DockerEngine.resume(record) == {:error, :not_found}
    end
  end

  describe "the Swarm driver" do
    defp service(mode, mounts \\ nil) do
      {:ok,
       %{
         "ID" => "s1",
         "Version" => %{"Index" => 7},
         "Spec" => %{
           "Name" => "app",
           "Mode" => mode,
           "TaskTemplate" => %{"ContainerSpec" => %{"Image" => "app:1", "Mounts" => mounts}}
         }
       }}
    end

    defp replicated(count), do: %{"Replicated" => %{"Replicas" => count}}

    defp task(node, state \\ "running"),
      do: %{"NodeID" => node, "DesiredState" => state, "Status" => %{"State" => state}}

    defp swarm(mode, tasks, nodes \\ 1) do
      daemon(%{
        "/services/app" => service(mode),
        "/services/s1" => service(mode),
        "/tasks" => {:ok, tasks},
        "/info" => {:ok, %{"Swarm" => %{"NodeID" => "n1", "Nodes" => nodes}}}
      })
    end

    test "lists a service's mounts, and none when it has none" do
      mounts = [
        %{"Type" => "volume", "Source" => "data", "Target" => "/data"},
        %{"Type" => "bind", "Source" => "/srv", "Target" => "/srv", "ReadOnly" => true},
        %{"Type" => "volume", "Target" => "/cache"}
      ]

      daemon(%{"/services/app" => service(replicated(1), mounts)})

      assert DockerSwarm.mounts("app") ==
               {:ok,
                [
                  %{type: "volume", source: "data", target: "/data", read_only: false},
                  %{type: "bind", source: "/srv", target: "/srv", read_only: true},
                  %{type: "volume", source: nil, target: "/cache", read_only: false}
                ]}

      daemon(%{"/services/app" => service(replicated(1))})
      assert DockerSwarm.mounts("app") == {:ok, []}
    end

    test "scales a service to none and back to as many as it had" do
      swarm(replicated(2), [task("n1"), task("n2", "shutdown")])
      {:ok, record} = DockerSwarm.pause_record("app")
      assert record == %{"id" => "s1", "replicas" => 2}

      swarm(replicated(2), [task("n1", "shutdown")])
      assert DockerSwarm.pause(record) == :ok
      assert_received {:post, "/services/s1/update?version=7", %{"Mode" => mode} = spec}
      assert mode == replicated(0)
      assert spec["TaskTemplate"]["ContainerSpec"]["Image"] == "app:1"

      assert DockerSwarm.resume(record) == :ok
      assert_received {:post, _path, %{"Mode" => mode}}
      assert mode == replicated(2)
    end

    test "is paused once every task has ended, not once Swarm has been asked" do
      test = self()
      record = %{"id" => "s1", "replicas" => 1}
      swarm(replicated(1), [])
      {:ok, tasks} = Agent.start_link(fn -> ["running", "running", "shutdown"] end)

      stub(DockerClient, :get, fn
        "/services/s1", _opts ->
          service(replicated(1))

        "/tasks" <> _, _opts ->
          state = Agent.get_and_update(tasks, fn [state | rest] -> {state, rest} end)
          send(test, {:task, state})
          {:ok, [%{"DesiredState" => "shutdown", "Status" => %{"State" => state}}]}
      end)

      assert DockerSwarm.pause(record) == :ok
      for state <- ["running", "running", "shutdown"], do: assert_received({:task, ^state})
    end

    # What the app wrote is on the node that runs it.
    test "is not paused when its tasks are on another node, or on one nobody knows" do
      swarm(replicated(1), [task("n2")], 2)
      assert DockerSwarm.pause_record("app") == {:error, {:on_another_node, ["n2"]}}

      swarm(replicated(2), [task("n1"), task("n2")], 2)
      assert DockerSwarm.pause_record("app") == {:error, {:on_another_node, ["n2"]}}

      swarm(replicated(0), [], 2)
      assert DockerSwarm.pause_record("app") == {:error, :node_unknown}

      swarm(replicated(0), [])
      assert DockerSwarm.pause_record("app") == {:ok, %{"id" => "s1", "replicas" => 0}}
    end

    test "leaves one scaled to none as it is, and refuses one that runs on every node" do
      swarm(replicated(0), [])
      record = %{"id" => "s1", "replicas" => 0}
      assert DockerSwarm.pause(record) == :ok
      assert DockerSwarm.resume(record) == :ok
      refute_received {:post, _path, _body}

      swarm(%{"Global" => %{}}, [task("n1")])

      assert DockerSwarm.pause_record("app") ==
               {:error, {:cannot_pause_service_mode, "Global"}}
    end
  end
end
