defmodule Homelab.Orchestrators.DockerEngineTest do
  @moduledoc """
  Drives `Homelab.Orchestrators.DockerEngine` — the plain (non-Swarm) Docker
  Engine implementation of the Orchestrator behaviour — entirely against the
  mocked Docker client.

  Every public function delegates to `Homelab.Docker.Client`, which dispatches to
  the module in `Process.get(:docker_client)`. We point that at
  `Homelab.Mocks.DockerClient` for *this process only* (no global state mutated,
  no daemon required) and assert on both the parsed return values and the exact
  requests issued. The private response parsers (`parse_container_status`,
  `parse_inspect_status`, `parse_stats`, `strip_docker_log_headers`, the
  health-string parsing, etc.) are exercised through the public boundary.
  """

  use Homelab.DataCase, async: true

  import Mox

  alias Homelab.Orchestrators.DockerEngine

  setup :verify_on_exit!

  # Route this process's Docker client to the mock (no global state mutated).
  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  # A minimal but complete spec map. The orchestrator reads it via dot/Map.get
  # access; tests override individual keys as needed.
  defp base_spec(overrides \\ %{}) do
    Map.merge(
      %{
        service_name: "myapp",
        image: "nginx:latest",
        network: "myapp_net",
        env: %{"FOO" => "bar"},
        labels: %{"homelab.managed" => "true"},
        memory_limit: 536_870_912,
        cpu_limit: 1_000_000_000,
        volumes: [],
        ports: []
      },
      overrides
    )
  end

  describe "deploy/1 — happy path" do
    test "ensures network, pulls image, creates + starts, returns {:ok, id}" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        send(test_pid, {:get, path})
        # Network already exists.
        {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn path, _opts ->
        send(test_pid, {:post_stream, path})
        :ok
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:post, path, body})

        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "container-abc123"}}

          String.ends_with?(path, "/start") ->
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      assert {:ok, "container-abc123"} = DockerEngine.deploy(base_spec())

      # Network check happened for the deployment network.
      assert_received {:get, "/networks/myapp_net"}

      # Image was pulled via a streaming POST with the URI-encoded image.
      assert_received {:post_stream, "/images/create?fromImage=nginx:latest"}

      # Container created with the service name in the query string.
      assert_received {:post, "/containers/create?name=myapp", create_body}
      assert create_body["Image"] == "nginx:latest"
      assert create_body["Env"] == ["FOO=bar"]
      assert create_body["Labels"] == %{"homelab.managed" => "true"}

      host = create_body["HostConfig"]
      assert host["Memory"] == 536_870_912
      assert host["NanoCpus"] == 1_000_000_000
      assert host["NetworkMode"] == "myapp_net"
      assert host["RestartPolicy"] == %{"Name" => "unless-stopped"}
      assert host["Mounts"] == []
      assert host["PortBindings"] == %{}

      # No ports/healthcheck on the base spec.
      refute Map.has_key?(create_body, "ExposedPorts")
      refute Map.has_key?(create_body, "Healthcheck")

      # Container started by id.
      assert_received {:post, "/containers/container-abc123/start", _}
    end

    test "skips the registry pull for locally-built images" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn path, _opts ->
        send(test_pid, {:post_stream, path})
        :ok
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") -> {:ok, %{"Id" => "built-cid"}}
          true -> {:ok, %{}}
        end
      end)

      spec = base_spec(%{image: "homelab-built/my-app:latest"})
      assert {:ok, "built-cid"} = DockerEngine.deploy(spec)

      # No image pull should have been attempted for the local-build namespace.
      refute_received {:post_stream, _}
    end

    test "sets the container User when the spec carries one (adopted uid:gid)" do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        if String.starts_with?(path, "/containers/create") do
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "cid"}}
        else
          {:ok, %{}}
        end
      end)

      assert {:ok, "cid"} = DockerEngine.deploy(base_spec(%{user: "999:999"}))
      assert_received {:create_body, body}
      assert body["User"] == "999:999"
    end

    test "omits User when the spec has none" do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        if String.starts_with?(path, "/containers/create") do
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "cid"}}
        else
          {:ok, %{}}
        end
      end)

      assert {:ok, "cid"} = DockerEngine.deploy(base_spec())
      assert_received {:create_body, body}
      refute Map.has_key?(body, "User")
    end

    test "builds mounts, ports, exposed ports and healthcheck into the payload" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        if String.starts_with?(path, "/containers/create") do
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "id1"}}
        else
          {:ok, %{}}
        end
      end)

      spec =
        base_spec(%{
          volumes: [
            %{target: "/data", source: "myapp_data", type: "volume"},
            %{target: "/host", source: "/srv/app", type: "bind"}
          ],
          ports: [%{internal: 80, external: 8080}],
          health_check: %{"Test" => ["CMD", "true"]}
        })

      assert {:ok, "id1"} = DockerEngine.deploy(spec)

      assert_received {:create_body, body}

      # Volume mount gets VolumeOptions; bind mount does not.
      # `ReadOnly` is always emitted. Omitting the key means read-write to the daemon,
      # which is how a mount the operator had deliberately made `:ro` came back writable
      # after adoption — the flag was captured and then had nowhere to go.
      assert body["HostConfig"]["Mounts"] == [
               %{
                 "Target" => "/data",
                 "Source" => "myapp_data",
                 "Type" => "volume",
                 "ReadOnly" => false,
                 "VolumeOptions" => %{}
               },
               %{
                 "Target" => "/host",
                 "Source" => "/srv/app",
                 "Type" => "bind",
                 "ReadOnly" => false
               }
             ]

      # Ports -> exposed ports + bindings (string host port).
      assert body["ExposedPorts"] == %{"80/tcp" => %{}}
      assert body["HostConfig"]["PortBindings"] == %{"80/tcp" => [%{"HostPort" => "8080"}]}

      # Healthcheck passed through verbatim.
      assert body["Healthcheck"] == %{"Test" => ["CMD", "true"]}
    end

    test "publishes a UDP port under /udp, and both transports of one port side by side" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        if String.starts_with?(path, "/containers/create") do
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "id1"}}
        else
          {:ok, %{}}
        end
      end)

      spec =
        base_spec(%{
          ports: [
            # The GameSpy master probe: UDP-only, and unreachable when published as tcp.
            %{internal: 27900, external: 27900, protocol: "udp"},
            %{internal: 18710, external: 18710, protocol: "tcp"},
            # One port, both transports — must not collapse to a single key.
            %{internal: 53, external: 53, protocol: "udp"},
            %{internal: 53, external: 53, protocol: "tcp"}
          ]
        })

      assert {:ok, "id1"} = DockerEngine.deploy(spec)
      assert_received {:create_body, body}

      assert body["ExposedPorts"] == %{
               "27900/udp" => %{},
               "18710/tcp" => %{},
               "53/udp" => %{},
               "53/tcp" => %{}
             }

      # ExposedPorts and PortBindings must agree on the protocol suffix, or the daemon
      # accepts the spec and the socket is simply never reachable.
      assert body["HostConfig"]["PortBindings"] == %{
               "27900/udp" => [%{"HostPort" => "27900"}],
               "18710/tcp" => [%{"HostPort" => "18710"}],
               "53/udp" => [%{"HostPort" => "53"}],
               "53/tcp" => [%{"HostPort" => "53"}]
             }
    end

    test "creates the deployment network when it does not yet exist" do
      test_pid = self()

      # Network missing -> create it. A daemon with swarm inactive gets a bridge.
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

        "/networks/" <> _ = path, _opts ->
          send(test_pid, {:get, path})
          {:error, {:not_found, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:post, path, body})

        cond do
          path == "/networks/create" -> {:ok, %{"Id" => "net1"}}
          String.starts_with?(path, "/containers/create") -> {:ok, %{"Id" => "id1"}}
          true -> {:ok, %{}}
        end
      end)

      assert {:ok, "id1"} = DockerEngine.deploy(base_spec())

      assert_received {:post, "/networks/create", %{"Name" => "myapp_net", "Driver" => "bridge"}}
    end
  end

  describe "deploy/1 — routing & bridge networks" do
    test "ensures the network AFTER pulling the image, immediately before create" do
      # Regression: doing ensure_network BEFORE the (slow) image pull left a window
      # where the fresh empty network could be removed before the container attached
      # ("network <name> not found" at create). Order must be: pull -> ensure_network
      # -> container create.
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
        _path, _opts -> {:error, {:not_found, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts ->
        send(test_pid, {:seq, :pull})
        :ok
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          path == "/networks/create" ->
            send(test_pid, {:seq, :ensure_network})
            {:ok, %{"Id" => "net"}}

          String.starts_with?(path, "/containers/create") ->
            send(test_pid, {:seq, :create})
            {:ok, %{"Id" => "cid"}}

          true ->
            {:ok, %{}}
        end
      end)

      assert {:ok, "cid"} = DockerEngine.deploy(base_spec())

      seq =
        for _ <- 1..3 do
          receive do
            {:seq, step} -> step
          after
            200 -> :none
          end
        end

      assert seq == [:pull, :ensure_network, :create]
    end

    test "connects bridge networks and the routing network when traefik enabled" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/version", _opts -> {:ok, %{"ApiVersion" => "1.55"}}
        _path, _opts -> {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "cid"}}

          String.ends_with?(path, "/connect") ->
            send(test_pid, {:connect, path, body})
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      spec =
        base_spec(%{
          bridge_networks: ["shared_net"],
          routing_networks: ["homelab-iab-internal"]
        })

      assert {:ok, "cid"} = DockerEngine.deploy(spec)

      assert_received {:connect, "/networks/shared_net/connect", %{"Container" => "cid"}}

      assert_received {:connect, "/networks/homelab-iab-internal/connect",
                       %{"Container" => "cid"}}
    end

    # A gluetun donor with routed children: SpecBuilder names ingress in
    # `bridge_networks` AND merges the children's `traefik.enable` onto it, so ingress
    # arrives twice. The second connect is a 403 that would fail the deploy.
    test "a donor asks for ingress once, not once per source that named it" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/version", _opts -> {:ok, %{"ApiVersion" => "1.55"}}
        _path, _opts -> {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "donor-cid"}}

          String.ends_with?(path, "/connect") ->
            send(test_pid, {:connect, path, body})
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      spec =
        base_spec(%{
          bridge_networks: ["homelab-iab-internal"],
          labels: %{"traefik.enable" => "true"}
        })

      assert {:ok, "donor-cid"} = DockerEngine.deploy(spec)

      assert_received {:connect, "/networks/homelab-iab-internal/connect",
                       %{"Container" => "donor-cid"}}

      refute_received {:connect, "/networks/homelab-iab-internal/connect", _body}
    end

    test "a 403 whose container IS on the network is the state we asked for" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        if path == "/networks/homelab-iab-internal" do
          {:ok, %{"Containers" => %{"cid-full-id" => %{"Name" => "myapp"}}}}
        else
          {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "cid-full-id"}}

          String.ends_with?(path, "/connect") ->
            {:error, {:http_error, 403, %{"message" => "endpoint already exists in network"}}}

          true ->
            send(test_pid, {:post, path})
            {:ok, %{}}
        end
      end)

      spec = base_spec(%{routing_networks: ["homelab-iab-internal"]})

      assert {:ok, "cid-full-id"} = DockerEngine.deploy(spec)
      assert_received {:post, "/containers/cid-full-id/start"}
    end

    test "a 403 whose container is NOT on the network still fails the deploy" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, %{"Containers" => %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "cid"}}

          String.ends_with?(path, "/connect") ->
            {:error, {:http_error, 403, %{"message" => "endpoint already exists in network"}}}

          true ->
            {:ok, %{}}
        end
      end)

      # The container never started, so it is removed.
      expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/cid?force=true", _opts ->
        {:ok, %{}}
      end)

      spec = base_spec(%{routing_networks: ["homelab-iab-internal"]})

      assert {:error, {:network_attach_failed, "homelab-iab-internal", _}} =
               DockerEngine.deploy(spec)
    end

    # THE ordering invariant, and the reason example.org served gateway timeouts off a
    # perfectly healthy container.
    #
    # Traefik's docker provider builds its config from the container START event. If the
    # ingress network is attached after the start, Traefik inspects a container that is
    # not on `homelab-iab-internal` yet, warns "Could not find network named ...", and
    # falls back to the tenant network -- an address it has no interface on. The later
    # `/connect` is not a container event, so nothing rebuilds the config and the backend
    # stays wrong indefinitely.
    #
    # Asserted as a SEQUENCE rather than "both calls happened", because both calls always
    # happened; it was only ever their order that was wrong.
    test "joins every network BEFORE starting, so Traefik cannot observe it unattached" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/version", _opts -> {:ok, %{"ApiVersion" => "1.55"}}
        _path, _opts -> {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            send(test_pid, {:seq, :create})
            {:ok, %{"Id" => "cid"}}

          path == "/networks/shared_net/connect" ->
            send(test_pid, {:seq, :connect_bridge})
            {:ok, %{}}

          path == "/networks/homelab-iab-internal/connect" ->
            send(test_pid, {:seq, :connect_ingress})
            {:ok, %{}}

          String.ends_with?(path, "/start") ->
            send(test_pid, {:seq, :start})
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      spec =
        base_spec(%{
          bridge_networks: ["shared_net"],
          routing_networks: ["homelab-iab-internal"]
        })

      assert {:ok, "cid"} = DockerEngine.deploy(spec)

      seq =
        for _ <- 1..4 do
          receive do
            {:seq, step} -> step
          after
            200 -> :none
          end
        end

      assert seq == [:create, :connect_bridge, :connect_ingress, :start]
    end

    # The recreate path is a second copy of create-and-start, and it carried the same
    # bug. A redeploy over an existing container is the COMMON case -- it is how every
    # image update lands -- so the invariant has to hold on the branch that actually
    # runs in production, not only on the first-ever deploy.
    test "joins before starting on the conflict/recreate path too" do
      test_pid = self()
      {:ok, seen} = Agent.start_link(fn -> false end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/myapp/json", _opts ->
          {:ok,
           %{
             "Id" => "old-cid",
             "State" => %{"Status" => "running", "Running" => true},
             "HostConfig" => %{"RestartPolicy" => %{"Name" => "on-failure"}}
           }}

        "/containers/cid/json", _opts ->
          {:ok, %{"State" => %{"Running" => true}}}

        "/containers/" <> _, _opts ->
          {:error, {:not_found, %{}}}

        _path, _opts ->
          {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
      stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            # First create conflicts with the container already there; the retry succeeds.
            if Agent.get_and_update(seen, fn s -> {s, true} end) do
              send(test_pid, {:seq, :create})
              {:ok, %{"Id" => "cid"}}
            else
              {:error, {:conflict, %{}}}
            end

          path == "/networks/homelab-iab-internal/connect" ->
            send(test_pid, {:seq, :connect_ingress})
            {:ok, %{}}

          String.ends_with?(path, "/start") ->
            send(test_pid, {:seq, :start})
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      spec = base_spec(%{routing_networks: ["homelab-iab-internal"]})

      assert {:ok, "cid"} = DockerEngine.deploy(spec)

      seq =
        for _ <- 1..3 do
          receive do
            {:seq, step} -> step
          after
            200 -> :none
          end
        end

      assert seq == [:create, :connect_ingress, :start]
    end

    test "does NOT connect the ingress network for a service_mode datastore (only the routed web joins ingress)" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "cid"}}

          String.ends_with?(path, "/connect") ->
            send(test_pid, {:connect, path, body})
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      spec = base_spec(%{service_mode: true})

      assert {:ok, "cid"} = DockerEngine.deploy(spec)

      # A :service datastore stays on the private app network only — it must never
      # be attached to the shared ingress network where Traefik lives.
      refute_received {:connect, "/networks/homelab-iab-internal/connect",
                       %{"Container" => "cid"}}
    end

    test "does NOT connect the routing network when neither traefik nor service_mode set" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "cid"}}

          String.ends_with?(path, "/connect") ->
            flunk("should not connect to any routing network: #{path}")

          true ->
            {:ok, %{}}
        end
      end)

      assert {:ok, "cid"} = DockerEngine.deploy(base_spec())
    end
  end

  # A host-network container has no endpoint of its own: `/networks/<n>/connect` on it
  # is refused by the daemon ("container sharing network namespace with another
  # container or host cannot be connected to any other network"), and there is no
  # backend IP for Traefik to route to even if it succeeded.
  describe "deploy/1 — host network" do
    defp host_network_spec(overrides \\ %{}) do
      base_spec(Map.merge(%{network: "host", host_network: true}, overrides))
    end

    test "sets NetworkMode host and never asks the daemon to create the host network" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        send(test_pid, {:get, path})
        {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:post, path, body})

        if String.starts_with?(path, "/containers/create"),
          do: {:ok, %{"Id" => "cid"}},
          else: {:ok, %{}}
      end)

      assert {:ok, "cid"} = DockerEngine.deploy(host_network_spec())

      assert_received {:post, "/containers/create?name=myapp", create_body}
      assert create_body["HostConfig"]["NetworkMode"] == "host"

      # `host` is predefined: not ours to create, and NOT removable — the driver-mismatch
      # path in Homelab.Docker.Network would otherwise try to recreate it.
      refute_received {:get, "/networks/host"}
    end

    test "attaches to nothing else, even carrying a routing label and bridge networks" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "cid"}}

          String.ends_with?(path, "/connect") ->
            send(test_pid, {:connect, path, body})
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      spec =
        host_network_spec(%{
          bridge_networks: ["shared_net"],
          labels: %{"traefik.enable" => "true"}
        })

      assert {:ok, "cid"} = DockerEngine.deploy(spec)
      refute_received {:connect, _path, _body}
    end

    test "never sends a network-scoped alias, which the daemon rejects outside a user network" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        if String.starts_with?(path, "/containers/create") do
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "cid"}}
        else
          {:ok, %{}}
        end
      end)

      spec = host_network_spec(%{network_aliases: ["mysql"]})
      assert {:ok, "cid"} = DockerEngine.deploy(spec)

      assert_received {:create_body, body}
      refute Map.has_key?(body, "NetworkingConfig")
    end
  end

  # These used to connect and disconnect TRAEFIK from `homelab_<tenant>_<app>_net`, a
  # per-deployment network nothing was ever attached to — so "severing a route" changed
  # nothing while reporting success, and Traefik kept routing to unhealthy apps and to
  # rolled-back releases. Traefik resolves a backend by the container's address on the
  # network named in its `traefik.docker.network` label, so it is the CONTAINER's
  # membership that decides reachability.
  describe "publish/2 and unpublish/2" do
    test "publish attaches the container to the ingress network" do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:post, path, body})
        {:ok, %{}}
      end)

      assert :ok = DockerEngine.publish("container-abc", "homelab-iab-internal")

      assert_received {:post, "/networks/homelab-iab-internal/connect",
                       %{"Container" => "container-abc"}}
    end

    test "unpublish detaches it, forcing past the container being live" do
      # Forcing is the point: severing a route means cutting traffic to something that
      # is running.
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:post, path, body})
        {:ok, %{}}
      end)

      assert :ok = DockerEngine.unpublish("container-abc", "homelab-iab-internal")

      assert_received {:post, "/networks/homelab-iab-internal/disconnect",
                       %{"Container" => "container-abc", "Force" => true}}
    end

    test "both are idempotent against a container already in the target state" do
      # The daemon answers 403 for an already-attached container, and 404 when the
      # container or network is gone. Both mean "already in the state we wanted".
      #
      # The network reports the container among its own, which is what makes the 403 a
      # genuine no-op rather than the stale endpoint tested below.
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        if String.starts_with?(path, "/networks/") do
          {:ok, %{"Containers" => %{"container-abc" => %{"Name" => "authair-web"}}}}
        else
          {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.ends_with?(path, "/connect") ->
            {:error, {:http_error, 403, "endpoint already exists in network"}}

          String.ends_with?(path, "/disconnect") ->
            {:error, {:http_error, 404, "no such container"}}

          true ->
            {:ok, %{}}
        end
      end)

      assert :ok = DockerEngine.publish("container-abc", "homelab-iab-internal")
      assert :ok = DockerEngine.unpublish("container-abc", "homelab-iab-internal")
    end

    test "unpublish takes a refusal as done only once the container is off the network" do
      refusal =
        {:http_error, 500,
         %{"message" => "container container-abc is not connected to network homelab_route_1"}}

      stub(Homelab.Mocks.DockerClient, :post, fn "/networks/homelab_route_1/disconnect", _, _ ->
        {:error, refusal}
      end)

      on = fn answer ->
        stub(Homelab.Mocks.DockerClient, :get, fn "/containers/container-abc/json", _ ->
          answer
        end)

        DockerEngine.unpublish("container-abc", "homelab_route_1")
      end

      networks = &{:ok, %{"NetworkSettings" => %{"Networks" => &1}}}
      failed = {:error, {:unpublish_failed, "container-abc", "homelab_route_1", refusal}}

      assert on.(networks.(%{"homelab_tenant_one" => %{}})) == :ok
      assert on.(networks.(%{"homelab_route_1" => %{}})) == failed
      assert on.({:error, {:connection_error, :closed}}) == failed
    end

    test "a 403 that is NOT 'already exists' is an error, not a silent success" do
      # 403 on connect means two different things. The daemon also returns it for a
      # container sharing another's network namespace, which can never be attached —
      # swallowing that would report success having done nothing, which is the whole
      # pattern this pass exists to remove. `Deployments.publish_deployment/1` declines
      # to call this for such a workload; this is the backstop.
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        if String.ends_with?(path, "/connect") do
          {:error,
           {:http_error, 403,
            "container sharing network namespace with another container or host " <>
              "cannot be connected to any other network"}}
        else
          {:ok, %{}}
        end
      end)

      assert {:error, {:publish_failed, "container-abc", "homelab-iab-internal", _}} =
               DockerEngine.publish("container-abc", "homelab-iab-internal")
    end

    test "the 403 body arrives decoded as a map, and is read as one" do
      # The daemon answers with JSON, so the body reaching us is `%{"message" => ...}`,
      # never the bare string. Matching that shape with `to_string/1` raised
      # Protocol.String.Chars mid-deploy instead of recognising an already-attached
      # container, turning a no-op into a crash.
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        if String.starts_with?(path, "/networks/") do
          {:ok, %{"Containers" => %{"container-abc" => %{"Name" => "authair-web"}}}}
        else
          {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        if String.ends_with?(path, "/connect") do
          {:error,
           {:http_error, 403,
            %{
              "message" =>
                "endpoint with name homelab_identity_authair-web already exists in " <>
                  "network homelab-iab-internal"
            }}}
        else
          {:ok, %{}}
        end
      end)

      assert :ok = DockerEngine.publish("container-abc", "homelab-iab-internal")
    end

    test "a stale endpoint of the same name is cleared, and the container really attached" do
      # "already exists" does not prove THIS container is on the network. Docker names an
      # endpoint after its container, so a redeploy that replaced
      # `homelab_identity_authair-web` collides with the endpoint its predecessor left
      # behind — and the new container is not attached at all. Reading that as success
      # would leave Traefik with no backend on a release that reported a working route.
      {:ok, connects} = Agent.start_link(fn -> 0 end)
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        cond do
          # The network holds the endpoint's NAME, but nothing of ours is attached.
          String.starts_with?(path, "/networks/") ->
            {:ok, %{"Containers" => %{"someone-else" => %{"Name" => "homelab-traefik"}}}}

          String.starts_with?(path, "/containers/") ->
            {:ok, %{"Name" => "/homelab_identity_authair-web"}}

          # `/info`, read while picking a driver for the network.
          true ->
            {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        cond do
          String.ends_with?(path, "/connect") ->
            attempt = Agent.get_and_update(connects, &{&1, &1 + 1})

            if attempt == 0 do
              {:error,
               {:http_error, 403,
                %{
                  "message" =>
                    "endpoint with name homelab_identity_authair-web already exists in " <>
                      "network homelab-iab-internal"
                }}}
            else
              {:ok, %{}}
            end

          String.ends_with?(path, "/disconnect") ->
            send(test_pid, {:disconnect, body})
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      assert :ok = DockerEngine.publish("container-abc", "homelab-iab-internal")

      # Cleared by endpoint NAME and forcibly: the container id addresses no live
      # endpoint, and a plain disconnect declines one whose container is gone.
      assert_received {:disconnect,
                       %{"Container" => "homelab_identity_authair-web", "Force" => true}}

      # The retry is the point — success here means attached, not merely tidied up.
      assert Agent.get(connects, & &1) == 2
    end

    test "a stale endpoint that cannot be reclaimed fails the publish" do
      # Fail closed. The workload is not on the network and we could not put it there,
      # so the release must roll back rather than report a route that will 502.
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        cond do
          String.starts_with?(path, "/networks/") -> {:ok, %{"Containers" => %{}}}
          String.starts_with?(path, "/containers/") -> {:ok, %{"Name" => "/authair-web"}}
          true -> {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.ends_with?(path, "/connect") ->
            {:error,
             {:http_error, 403,
              %{"message" => "endpoint with name authair-web already exists in network x"}}}

          String.ends_with?(path, "/disconnect") ->
            {:error, {:http_error, 500, %{"message" => "endpoint not found"}}}

          true ->
            {:ok, %{}}
        end
      end)

      assert {:error,
              {:publish_failed, "container-abc", "homelab-iab-internal", {:stale_endpoint, _}}} =
               DockerEngine.publish("container-abc", "homelab-iab-internal")
    end

    test "a network that cannot be read fails the publish rather than assuming success" do
      # An unreadable network is not evidence of attachment. Guessing :ok here would be
      # the same silent no-op in a quieter costume.
      #
      # `ensure_network/1` reads the network before the connect, and the attachment check
      # reads it again afterwards. Only the second read fails, so the failure lands on
      # the branch under test instead of short-circuiting the publish before it starts.
      {:ok, reads} = Agent.start_link(fn -> 0 end)

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        cond do
          String.starts_with?(path, "/networks/") ->
            case Agent.get_and_update(reads, &{&1, &1 + 1}) do
              0 -> {:ok, %{"Driver" => "bridge"}}
              _ -> {:error, {:connection_error, :closed}}
            end

          String.starts_with?(path, "/containers/") ->
            {:ok, %{"Name" => "/authair-web"}}

          true ->
            {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        if String.ends_with?(path, "/connect") do
          {:error,
           {:http_error, 403,
            %{"message" => "endpoint with name authair-web already exists in network x"}}}
        else
          {:ok, %{}}
        end
      end)

      assert {:error, {:publish_failed, "container-abc", "homelab-iab-internal", _}} =
               DockerEngine.publish("container-abc", "homelab-iab-internal")
    end

    test "a decoded 403 body that is NOT 'already exists' still errors" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        if String.ends_with?(path, "/connect") do
          {:error,
           {:http_error, 403,
            %{
              "message" =>
                "container sharing network namespace with another container or host " <>
                  "cannot be connected to any other network"
            }}}
        else
          {:ok, %{}}
        end
      end)

      assert {:error, {:publish_failed, "container-abc", "homelab-iab-internal", _}} =
               DockerEngine.publish("container-abc", "homelab-iab-internal")
    end

    test "the network is a parameter, not a constant baked into the driver" do
      # A workload can be reached over a network other than the default ingress one —
      # hardcoding a single name would make that inexpressible.
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:post, path, body})
        {:ok, %{}}
      end)

      assert :ok = DockerEngine.publish("container-abc", "some-other-net")

      assert_received {:post, "/networks/some-other-net/connect",
                       %{"Container" => "container-abc"}}
    end

    test "a deployment with no container is a no-op, not a request for `nil`" do
      assert :ok = DockerEngine.publish(nil, "homelab-iab-internal")
      assert :ok = DockerEngine.unpublish(nil, "homelab-iab-internal")
    end
  end

  describe "ingress attach failures" do
    test "a failed ingress connect fails the DEPLOY instead of reporting success" do
      # Both connect calls used to have their results discarded, and deploy/1 returned
      # {:ok, id} regardless. A routed app that could not join the network Traefik
      # resolves backends on went `:running` and served 502s with nothing in any log.
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") -> {:ok, %{"Id" => "cid"}}
          String.ends_with?(path, "/connect") -> {:error, :network_gone}
          true -> {:ok, %{}}
        end
      end)

      # The container never started, so it is removed.
      expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/cid?force=true", _opts ->
        {:ok, %{}}
      end)

      spec = base_spec(%{routing_networks: ["homelab-iab-internal"]})

      assert {:error, {:network_attach_failed, "homelab-iab-internal", :network_gone}} =
               DockerEngine.deploy(spec)
    end

    test "a failed BRIDGE attach fails the deploy too" do
      # This is how a gluetun donor is multi-homed onto ingress so its children's routes
      # resolve. Silently skipping it produces a tunnel whose apps are unreachable.
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/version", _opts -> {:ok, %{"ApiVersion" => "1.55"}}
        _path, _opts -> {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") -> {:ok, %{"Id" => "cid"}}
          String.ends_with?(path, "/connect") -> {:error, :boom}
          true -> {:ok, %{}}
        end
      end)

      # The container never started, so it is removed.
      expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/cid?force=true", _opts ->
        {:ok, %{}}
      end)

      spec = base_spec(%{bridge_networks: ["shared_net"]})

      assert {:error, {:network_attach_failed, "shared_net", :boom}} = DockerEngine.deploy(spec)
    end
  end

  describe "host port interfaces" do
    test "a loopback-bound port reaches the daemon pinned to that interface" do
      # Omitting HostIp means 0.0.0.0. An adopted `127.0.0.1:5432:5432` database that
      # was deliberately reachable only from the host was republished on the LAN, and
      # the port number and protocol both survived so nothing looked wrong.
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        if String.starts_with?(path, "/containers/create") do
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "cid"}}
        else
          {:ok, %{}}
        end
      end)

      spec =
        base_spec(%{
          ports: [
            %{internal: 5432, external: 5432, protocol: "tcp", host_ip: "127.0.0.1"},
            %{internal: 8080, external: 8080, protocol: "tcp", host_ip: nil}
          ]
        })

      assert {:ok, "cid"} = DockerEngine.deploy(spec)
      assert_received {:create_body, body}

      bindings = body["HostConfig"]["PortBindings"]

      assert bindings["5432/tcp"] == [%{"HostPort" => "5432", "HostIp" => "127.0.0.1"}]
      # No interface means every interface — omit the key rather than inventing 0.0.0.0.
      assert bindings["8080/tcp"] == [%{"HostPort" => "8080"}]
    end
  end

  describe "read-only mounts" do
    test "a read-only volume reaches the daemon as ReadOnly" do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        if String.starts_with?(path, "/containers/create") do
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "cid"}}
        else
          {:ok, %{}}
        end
      end)

      spec =
        base_spec(%{
          volumes: [
            %{target: "/media", source: "/srv/media", type: "bind", read_only: true},
            %{target: "/data", source: "app_data", type: "volume", read_only: false}
          ]
        })

      assert {:ok, "cid"} = DockerEngine.deploy(spec)
      assert_received {:create_body, body}

      [media, data] = body["HostConfig"]["Mounts"]
      assert media["ReadOnly"] == true
      assert data["ReadOnly"] == false
    end
  end

  # A container in ANOTHER container's namespace is defined by what it OMITS, exactly
  # like host networking: the daemon REJECTS port bindings, a NetworkingConfig and a
  # network connect alongside a container network mode rather than ignoring them, so
  # emitting one fails the deploy outright.
  describe "deploy/1 — shared network namespace" do
    defp netns_spec(overrides \\ %{}) do
      base_spec(
        Map.merge(%{network: "container:gluetun-abc", netns_child: true, ports: []}, overrides)
      )
    end

    test "sets NetworkMode to the donor container and never tries to CREATE that network" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        send(test_pid, {:get, path})
        {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:post, path, body})

        if String.starts_with?(path, "/containers/create"),
          do: {:ok, %{"Id" => "cid"}},
          else: {:ok, %{}}
      end)

      assert {:ok, "cid"} = DockerEngine.deploy(netns_spec())

      assert_received {:post, "/containers/create?name=myapp", create_body}
      assert create_body["HostConfig"]["NetworkMode"] == "container:gluetun-abc"

      # `container:<id>` is not a network name. Inspecting it 404s, which reads as "does
      # not exist" — and the next thing that happens is a network being created by that
      # literal name.
      refute_received {:get, "/networks/container:gluetun-abc"}
    end

    test "attaches to nothing else, even carrying a routing label" do
      # Its route is served by the DONOR's labels; `/networks/<n>/connect` on a container
      # in another's namespace fails with the same error host networking gets.
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "cid"}}

          String.ends_with?(path, "/connect") ->
            send(test_pid, {:connect, path, body})
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      spec = netns_spec(%{labels: %{"traefik.enable" => "true"}})

      assert {:ok, "cid"} = DockerEngine.deploy(spec)
      refute_received {:connect, _path, _body}
    end

    test "never sends a NetworkingConfig, which the daemon rejects as a conflicting option" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        if String.starts_with?(path, "/containers/create") do
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "cid"}}
        else
          {:ok, %{}}
        end
      end)

      assert {:ok, "cid"} = DockerEngine.deploy(netns_spec(%{network_aliases: ["sonarr"]}))

      assert_received {:create_body, body}
      refute Map.has_key?(body, "NetworkingConfig")
      assert body["HostConfig"]["PortBindings"] == %{}
      refute Map.has_key?(body, "ExposedPorts")
    end

    test "a DONOR is attached to ingress via its bridge networks" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        if path == "/version", do: {:ok, %{"ApiVersion" => "1.55"}}, else: {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "donor-cid"}}

          String.ends_with?(path, "/connect") ->
            send(test_pid, {:connect, path, body})
            {:ok, %{}}

          true ->
            {:ok, %{}}
        end
      end)

      spec = base_spec(%{bridge_networks: ["homelab-iab-internal"]})
      assert {:ok, "donor-cid"} = DockerEngine.deploy(spec)

      assert_received {:connect, "/networks/homelab-iab-internal/connect",
                       %{
                         "Container" => "donor-cid"
                       }}
    end
  end

  # Ingress always attaches last, so without a priority it wins a donor's default route.
  describe "deploy/1 — default route on a multi-homed donor" do
    defp create_body_with_daemon(spec, api_version) do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/version", _opts ->
          if api_version, do: {:ok, %{"ApiVersion" => api_version}}, else: {:ok, %{}}

        _path, _opts ->
          {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        if String.starts_with?(path, "/containers/create") do
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "cid"}}
        else
          {:ok, %{}}
        end
      end)

      assert {:ok, "cid"} = DockerEngine.deploy(spec)
      assert_received {:create_body, body}
      body
    end

    test "a donor pins its default route to the tenant network it is created on" do
      body =
        create_body_with_daemon(base_spec(%{bridge_networks: ["homelab-iab-internal"]}), "1.55")

      assert body["NetworkingConfig"]["EndpointsConfig"]["myapp_net"]["GwPriority"] == 100
      assert body["HostConfig"]["NetworkMode"] == "myapp_net"
    end

    # Donor-only on purpose: writing this for every routed workload would move the egress
    # path, and the source subnet upstreams see, across a whole install in one redeploy.
    test "a single-homed workload keeps the daemon's own choice of default route" do
      body = create_body_with_daemon(base_spec(%{labels: %{"traefik.enable" => "true"}}), "1.55")

      refute Map.has_key?(body, "NetworkingConfig")
    end

    test "aliases and the gateway priority share the one endpoint the daemon accepts" do
      spec =
        base_spec(%{
          bridge_networks: ["homelab-iab-internal"],
          network_aliases: ["gluetun", "vpn"]
        })

      endpoint =
        create_body_with_daemon(spec, "1.55")["NetworkingConfig"]["EndpointsConfig"]["myapp_net"]

      assert endpoint["Aliases"] == ["gluetun", "vpn"]
      assert endpoint["GwPriority"] == 100
    end

    # Below API 1.48 the daemon drops the field silently and it reads back as 0.
    test "a daemon too old for GwPriority is left alone, not sent a field it discards" do
      body =
        create_body_with_daemon(base_spec(%{bridge_networks: ["homelab-iab-internal"]}), "1.45")

      refute Map.has_key?(body, "NetworkingConfig")
    end

    test "a daemon that will not say what it speaks is treated as too old" do
      body = create_body_with_daemon(base_spec(%{bridge_networks: ["homelab-iab-internal"]}), nil)

      refute Map.has_key?(body, "NetworkingConfig")
    end

    # The daemon rejects `NetworkingConfig` alongside a container or host network mode.
    test "a netns child and a host-network container are never sent one" do
      child =
        base_spec(%{
          network: "container:gluetun-abc",
          netns_child: true,
          bridge_networks: ["homelab-iab-internal"]
        })

      host =
        base_spec(%{
          network: "host",
          host_network: true,
          bridge_networks: ["homelab-iab-internal"]
        })

      refute Map.has_key?(create_body_with_daemon(child, "1.55"), "NetworkingConfig")
      refute Map.has_key?(create_body_with_daemon(host, "1.55"), "NetworkingConfig")
    end
  end

  describe "restart policy" do
    defp create_body_for(spec) do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/containers/create?name=" <> _rest, body, _opts ->
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "c123"}}

        _path, _body, _opts ->
          {:ok, %{}}
      end)

      assert {:ok, "c123"} = DockerEngine.deploy(spec)
      assert_received {:create_body, body}
      body["HostConfig"]["RestartPolicy"]
    end

    test "a spec with no policy comes back whenever the daemon does" do
      assert create_body_for(base_spec()) == %{"Name" => "unless-stopped"}
    end

    test "on-failure carries its retry count" do
      policy = create_body_for(base_spec(%{restart_policy: "on-failure"}))
      assert %{"Name" => "on-failure", "MaximumRetryCount" => 3} = policy
    end

    test "other policies omit the retry count the daemon would reject" do
      # MaximumRetryCount is only valid alongside on-failure; sending it with `always`
      # is a 400, not an ignored field.
      for name <- ~w(always unless-stopped no) do
        policy = create_body_for(base_spec(%{restart_policy: name}))
        assert policy == %{"Name" => name}
      end
    end
  end

  describe "apply_default_restart_policy/1" do
    @on_failure %{"Name" => "on-failure", "MaximumRetryCount" => 3}

    # Answers the inspect with a container in `status` on `policy`, and reports updates.
    defp container_on(status, policy) do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn "/containers/c1/json", _opts ->
        {:ok, %{"State" => %{"Status" => status}, "HostConfig" => %{"RestartPolicy" => policy}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn "/containers/c1/update", body, _opts ->
        send(test_pid, {:updated, body})
        {:ok, %{"Warnings" => nil}}
      end)
    end

    test "gives a running container on the former default the current one" do
      container_on("running", @on_failure)

      assert :ok = DockerEngine.apply_default_restart_policy("c1")
      assert_received {:updated, %{"RestartPolicy" => %{"Name" => "unless-stopped"}}}
    end

    test "leaves any other policy as it is, another number of attempts included" do
      for policy <- [
            %{"Name" => "no", "MaximumRetryCount" => 0},
            %{"Name" => "always", "MaximumRetryCount" => 0},
            %{"Name" => "unless-stopped", "MaximumRetryCount" => 0},
            %{"Name" => "on-failure", "MaximumRetryCount" => 5}
          ] do
        container_on("running", policy)
        assert :ok = DockerEngine.apply_default_restart_policy("c1")
      end

      refute_received {:updated, _}
    end

    # The daemon starts an exited `unless-stopped` container when it starts, so a job that
    # had finished would run again.
    test "leaves a container that is not running as it is" do
      for status <- ["exited", "created", "restarting", "paused", "dead"] do
        container_on(status, @on_failure)
        assert :ok = DockerEngine.apply_default_restart_policy("c1")
      end

      refute_received {:updated, _}
    end

    test "says what the daemon refused" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, :econnrefused} end)

      assert {:error, :econnrefused} = DockerEngine.apply_default_restart_policy("c1")
    end
  end

  describe "kernel privileges" do
    defp host_config_for(spec) do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/containers/create?name=" <> _rest, body, _opts ->
          send(test_pid, {:create_body, body})
          {:ok, %{"Id" => "c123"}}

        _path, _body, _opts ->
          {:ok, %{}}
      end)

      assert {:ok, "c123"} = DockerEngine.deploy(spec)
      assert_received {:create_body, body}
      body["HostConfig"]
    end

    test "capabilities land on CapAdd/CapDrop" do
      host_config =
        host_config_for(base_spec(%{capabilities_add: ["NET_ADMIN"], capabilities_drop: ["ALL"]}))

      assert host_config["CapAdd"] == ["NET_ADMIN"]
      assert host_config["CapDrop"] == ["ALL"]
    end

    test "an empty capability list is omitted rather than sent as []" do
      host_config = host_config_for(base_spec(%{capabilities_add: [], capabilities_drop: []}))

      refute Map.has_key?(host_config, "CapAdd")
      refute Map.has_key?(host_config, "CapDrop")
    end

    test "devices land on Devices in the daemon's shape" do
      spec =
        base_spec(%{
          devices: [
            %{
              "host_path" => "/dev/net/tun",
              "container_path" => "/dev/net/tun",
              "permissions" => "rwm"
            }
          ]
        })

      assert host_config_for(spec)["Devices"] == [
               %{
                 "PathOnHost" => "/dev/net/tun",
                 "PathInContainer" => "/dev/net/tun",
                 "CgroupPermissions" => "rwm"
               }
             ]
    end

    test "sysctls land on Sysctls" do
      spec = base_spec(%{sysctls: %{"net.ipv4.conf.all.src_valid_mark" => "1"}})

      assert host_config_for(spec)["Sysctls"] == %{"net.ipv4.conf.all.src_valid_mark" => "1"}
    end

    test "an empty sysctl map is omitted" do
      refute Map.has_key?(host_config_for(base_spec(%{sysctls: %{}})), "Sysctls")
    end

    test "operator devices and an AMD GPU's device nodes COEXIST" do
      # `HostConfig.Devices` has two producers and is a single API key. A plain put
      # meant whichever ran second erased the other: a ROCm workload that also passes a
      # USB dongle would lose /dev/kfd and fail as what looks like a driver bug.
      spec =
        base_spec(%{
          gpu: %{vendor: "amd", count: 1, devices: "all", kind: "AMD-GPU"},
          devices: [
            %{
              "host_path" => "/dev/ttyUSB0",
              "container_path" => "/dev/ttyUSB0",
              "permissions" => "rw"
            }
          ]
        })

      paths = Enum.map(host_config_for(spec)["Devices"], & &1["PathInContainer"])

      assert "/dev/kfd" in paths
      assert "/dev/dri" in paths
      assert "/dev/ttyUSB0" in paths
    end

    test "a device requested by BOTH the operator and the GPU branch appears once" do
      spec =
        base_spec(%{
          gpu: %{vendor: "amd", count: 1, devices: "all", kind: "AMD-GPU"},
          devices: [
            %{"host_path" => "/dev/dri", "container_path" => "/dev/dri", "permissions" => "rwm"}
          ]
        })

      paths = Enum.map(host_config_for(spec)["Devices"], & &1["PathInContainer"])

      assert Enum.count(paths, &(&1 == "/dev/dri")) == 1
    end
  end

  describe "deploy/1 — failure branches" do
    test "returns {:error, {:pull_failed, image, reason}} when the image pull fails" do
      # ...and the daemon does not already hold the image. A pull failure alone is not
      # fatal when it does — see the locally-built case below.
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/images/" <> _rest, _opts -> {:error, {:not_found, "no such image"}}
        _path, _opts -> {:ok, %{}}
      end)

      expect(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts ->
        {:error, :timeout}
      end)

      assert {:error, {:pull_failed, "nginx:latest", :timeout}} =
               DockerEngine.deploy(base_spec())
    end

    # An image no registry has (an adopted compose `build:` image, a bare image id) has
    # nothing newer to fetch. Failing the pull rolled the cutover back on an image the
    # daemon was holding the whole time.
    test "a pull failure is survivable for a :host_only image the daemon already holds" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts ->
        {:error, :unauthorized}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/containers/create?name=" <> _rest, _body, _opts -> {:ok, %{"Id" => "c123"}}
        _path, _body, _opts -> {:ok, %{}}
      end)

      assert {:ok, "c123"} = DockerEngine.deploy(base_spec(%{image_source: :host_only}))
    end

    test "a :registry image fails hard even when the daemon holds it locally" do
      # The regression that makes a version change trustworthy. The daemon answers
      # /images/<ref>/json for the OLD image under a ref that still resolves, so the
      # old code called this a success and the operator was told they had upgraded.
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts ->
        {:error, :unauthorized}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/containers/create?name=" <> _rest, _body, _opts -> {:ok, %{"Id" => "c123"}}
        _path, _body, _opts -> {:ok, %{}}
      end)

      assert {:error, {:pull_failed, "nginx:latest", :unauthorized}} =
               DockerEngine.deploy(base_spec(%{image_source: :registry}))
    end

    test "a spec that does not declare an image source fails closed" do
      # Guessing :local would mean a deploy that reports success while running the
      # wrong image, so the absent case must be the strict one.
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts ->
        {:error, :unauthorized}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/containers/create?name=" <> _rest, _body, _opts -> {:ok, %{"Id" => "c123"}}
        _path, _body, _opts -> {:ok, %{}}
      end)

      assert {:error, {:pull_failed, _image, :unauthorized}} = DockerEngine.deploy(base_spec())
    end

    test "a locally-built image still skips the pull entirely" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/containers/create?name=" <> _rest, _body, _opts -> {:ok, %{"Id" => "c123"}}
        _path, _body, _opts -> {:ok, %{}}
      end)

      # No post_stream stub: reaching the pull at all would fail the test.
      assert {:ok, "c123"} = DockerEngine.deploy(base_spec(%{image: "homelab-built/app:v1"}))
    end

    test "propagates a container create failure" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/containers/create?name=myapp",
                                                   _body,
                                                   _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerEngine.deploy(base_spec())
    end

    test "propagates a start failure after a successful create" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        cond do
          String.starts_with?(path, "/containers/create") -> {:ok, %{"Id" => "cid"}}
          String.ends_with?(path, "/start") -> {:error, {:http_error, 500, %{}}}
          true -> {:ok, %{}}
        end
      end)

      # The container never started, so it is removed.
      expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/cid?force=true", _opts ->
        {:ok, %{}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerEngine.deploy(base_spec())
    end

    test "fails when ensure_network create fails" do
      # pull runs first now, so it must succeed for the flow to reach ensure_network
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
        _path, _opts -> {:error, {:not_found, %{}}}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/create", _body, _opts ->
        {:error, :boom}
      end)

      assert {:error, {:network_create_failed, :boom}} = DockerEngine.deploy(base_spec())
    end
  end

  describe "deploy/1 — name conflict recovery" do
    # The old container's inspect, by name and later by id once it has been renamed.
    defp stub_conflict_daemon(test_pid, new_state) do
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        case path do
          "/containers/myapp/json" ->
            {:ok,
             %{
               "Id" => "old-cid",
               "Name" => "/myapp",
               "State" => %{"Status" => "running", "Running" => true},
               "HostConfig" => %{"RestartPolicy" => %{"Name" => "unless-stopped"}}
             }}

          "/containers/old-cid/json" ->
            {:ok, %{"Id" => "old-cid", "Name" => "/myapp-previous"}}

          "/containers/new-cid/json" ->
            {:ok, %{"State" => new_state}}

          "/containers/" <> _ ->
            {:error, {:not_found, %{}}}

          _ ->
            {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        send(test_pid, {:call, :delete, path, nil})
        {:ok, %{}}
      end)
    end

    defp calls do
      receive do
        {:call, method, path, body} -> [{method, path, body} | calls()]
      after
        0 -> []
      end
    end

    test "on a 409 conflict, keeps the old container stopped until the new one runs" do
      test_pid = self()
      stub_conflict_daemon(test_pid, %{"Status" => "running", "Running" => true})

      # First create -> conflict; second create -> success.
      {:ok, agent} = Agent.start_link(fn -> 0 end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:call, :post, path, body})

        if String.starts_with?(path, "/containers/create") do
          n = Agent.get_and_update(agent, fn n -> {n, n + 1} end)
          if n == 0, do: {:error, {:conflict, %{}}}, else: {:ok, %{"Id" => "new-cid"}}
        else
          {:ok, %{}}
        end
      end)

      assert {:ok, "new-cid"} = DockerEngine.deploy(base_spec())

      assert [
               {:post, "/containers/create?name=myapp", _},
               {:post, "/containers/old-cid/stop", nil},
               {:post, "/containers/old-cid/update", %{"RestartPolicy" => %{"Name" => "no"}}},
               {:post, "/containers/old-cid/rename?name=myapp-previous", nil},
               {:post, "/containers/create?name=myapp", _},
               {:post, "/containers/new-cid/start", nil},
               {:delete, "/containers/old-cid?force=true", nil}
             ] = calls()
    end

    test "returns the error when the recreate after a conflict also fails, and restarts the old one" do
      test_pid = self()
      stub_conflict_daemon(test_pid, %{})

      {:ok, agent} = Agent.start_link(fn -> 0 end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:call, :post, path, body})

        if String.starts_with?(path, "/containers/create") do
          n = Agent.get_and_update(agent, fn n -> {n, n + 1} end)
          if n == 0, do: {:error, {:conflict, %{}}}, else: {:error, :still_broken}
        else
          {:ok, %{}}
        end
      end)

      assert {:error, :still_broken} = DockerEngine.deploy(base_spec())

      assert [
               {:post, "/containers/create?name=myapp", _},
               {:post, "/containers/old-cid/stop", nil},
               {:post, "/containers/old-cid/update", %{"RestartPolicy" => %{"Name" => "no"}}},
               {:post, "/containers/old-cid/rename?name=myapp-previous", nil},
               {:post, "/containers/create?name=myapp", _},
               {:post, "/containers/old-cid/rename?name=myapp", nil},
               {:post, "/containers/old-cid/update",
                %{"RestartPolicy" => %{"Name" => "unless-stopped"}}},
               {:post, "/containers/old-cid/start", nil}
             ] = calls()
    end
  end

  describe "undeploy/1" do
    test "stops, force-removes, prunes empty *_net deployment networks, returns :ok" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        case path do
          "/containers/svc1/json" ->
            {:ok, %{"NetworkSettings" => %{"Networks" => %{"myapp_net" => %{}, "bridge" => %{}}}}}

          "/networks/myapp_net" ->
            # Empty deployment network -> eligible for pruning.
            {:ok, %{"Containers" => %{}}}

          _ ->
            {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        send(test_pid, {:post, path})
        {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        send(test_pid, {:delete, path})
        {:ok, %{}}
      end)

      assert :ok = DockerEngine.undeploy("svc1")

      assert_received {:post, "/containers/svc1/stop"}
      assert_received {:delete, "/containers/svc1?force=true"}
      # Only the *_net network is pruned (bridge is filtered out).
      assert_received {:delete, "/networks/myapp_net"}
      refute_received {:delete, "/networks/bridge"}
    end

    test "treats a not_found on remove as :ok" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/containers/gone/json", _opts ->
        {:error, {:not_found, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn _path, _body, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert :ok = DockerEngine.undeploy("gone")
    end

    test "does not prune a non-empty deployment network" do
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        case path do
          "/containers/svc1/json" ->
            {:ok, %{"NetworkSettings" => %{"Networks" => %{"busy_net" => %{}}}}}

          "/networks/busy_net" ->
            {:ok, %{"Containers" => %{"other" => %{}}}}

          _ ->
            {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn _path, _body, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        refute path == "/networks/busy_net", "must not prune a non-empty network"
        {:ok, %{}}
      end)

      assert :ok = DockerEngine.undeploy("svc1")
    end

    test "propagates a remove error (other than not_found) and skips pruning" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/containers/svc1/json", _opts ->
        {:ok, %{"NetworkSettings" => %{"Networks" => %{"myapp_net" => %{}}}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn _path, _body, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        # Only the container delete should be attempted; no network prune.
        assert path == "/containers/svc1?force=true"
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerEngine.undeploy("svc1")
    end
  end

  describe "restart/1" do
    test "POSTs /restart and returns :ok" do
      expect(Homelab.Mocks.DockerClient, :post, fn "/containers/svc1/restart", _body, _opts ->
        {:ok, %{}}
      end)

      assert :ok = DockerEngine.restart("svc1")
    end

    test "propagates a client error" do
      expect(Homelab.Mocks.DockerClient, :post, fn "/containers/svc1/restart", _body, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert {:error, {:not_found, %{}}} = DockerEngine.restart("svc1")
    end
  end

  describe "list_services/0 — parse_container_status + parse_health_string" do
    test "maps container states and parses health from the Status string" do
      containers = [
        %{
          "Id" => "id-run",
          "Names" => ["/web"],
          "State" => "running",
          "Status" => "Up 2 minutes (healthy)",
          "NetworkSettings" => %{"Networks" => %{"apps" => %{}, "traefik" => %{}}},
          "HostConfig" => %{"NetworkMode" => "apps"},
          "Image" => "nginx",
          "Labels" => %{"homelab.managed" => "true"}
        },
        %{
          "Id" => "id-unhealthy",
          "Names" => ["/api"],
          "State" => "running",
          "Status" => "Up 5 minutes (unhealthy)",
          "HostConfig" => %{"NetworkMode" => "container:id-run"},
          "Image" => "api",
          "Labels" => %{}
        },
        %{
          "Id" => "id-starting",
          "Names" => ["/cache"],
          "State" => "running",
          "Status" => "Up 1 second (health: starting)",
          "Image" => "redis",
          "Labels" => %{}
        },
        %{
          "Id" => "id-exit",
          "Names" => ["/worker"],
          "State" => "exited",
          "Status" => "Exited (0) 3 minutes ago",
          "Image" => "worker"
        },
        %{
          "Id" => "id-dead",
          "Names" => ["/zombie"],
          "State" => "dead",
          "Status" => "Dead"
        },
        %{
          "Id" => "id-created",
          "Names" => ["/new"],
          "State" => "created",
          "Status" => "Created"
        }
      ]

      expect(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        assert String.starts_with?(path, "/containers/json?all=true&filters=")
        # Filters carry the homelab.managed=true label, URI-encoded.
        assert String.contains?(path, URI.encode("homelab.managed=true"))
        {:ok, containers}
      end)

      assert {:ok, services} = DockerEngine.list_services()
      by_id = Map.new(services, &{&1.id, &1})

      assert by_id["id-run"].state == :running
      assert by_id["id-run"].health == :healthy
      assert by_id["id-run"].name == "web"
      assert by_id["id-run"].replicas == 1
      assert Enum.sort(by_id["id-run"].networks) == ["apps", "traefik"]
      assert by_id["id-exit"].networks == []
      assert by_id["id-run"].network_of == nil
      assert by_id["id-unhealthy"].network_of == "id-run"
      assert by_id["id-run"].image == "nginx"
      assert by_id["id-run"].labels == %{"homelab.managed" => "true"}

      assert by_id["id-unhealthy"].health == :unhealthy
      assert by_id["id-starting"].health == :starting

      assert by_id["id-exit"].state == :stopped
      assert by_id["id-exit"].health == :none
      assert by_id["id-exit"].replicas == 0

      assert by_id["id-dead"].state == :failed
      assert by_id["id-created"].state == :pending
      # No Status string at all -> :none.
      assert by_id["id-dead"].health == :none
    end

    test "reads what a container that is down exited with, and says when it is being restarted" do
      listed = fn id, state, status -> %{"Id" => id, "State" => state, "Status" => status} end

      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok,
         [
           listed.("looping", "restarting", "Restarting (3) 5 seconds ago"),
           listed.("finished", "exited", "Exited (0) 2 hours ago"),
           listed.("killed", "exited", "Exited (137) 2 hours ago"),
           listed.("up", "running", "Up 3 minutes")
         ]}
      end)

      assert {:ok, services} = DockerEngine.list_services()

      assert Enum.map(services, &{&1.id, &1.state, &1.exit_code}) == [
               {"looping", :restarting, 3},
               {"finished", :stopped, 0},
               {"killed", :stopped, 137},
               {"up", :running, nil}
             ]
    end

    test "tolerates missing Names/Image/Labels with safe defaults" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, [%{"Id" => "bare", "State" => "running"}]}
      end)

      assert {:ok, [svc]} = DockerEngine.list_services()
      assert svc.name == ""
      assert svc.image == ""
      assert svc.labels == %{}
      assert svc.health == :none
    end

    test "propagates a client error" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerEngine.list_services()
    end
  end

  describe "get_service/1 — parse_inspect_status + map_inspect_state" do
    test "maps Running=true to :running with structured health" do
      body = %{
        "Id" => "cid",
        "Name" => "/web",
        "Config" => %{"Image" => "nginx", "Labels" => %{"a" => "b"}},
        "State" => %{"Running" => true, "Health" => %{"Status" => "healthy"}}
      }

      expect(Homelab.Mocks.DockerClient, :get, fn "/containers/cid/json", _opts ->
        {:ok, body}
      end)

      assert {:ok, svc} = DockerEngine.get_service("cid")
      assert svc.id == "cid"
      assert svc.name == "web"
      assert svc.state == :running
      assert svc.health == :healthy
      assert svc.replicas == 1
      assert svc.image == "nginx"
      assert svc.labels == %{"a" => "b"}
    end

    test "maps Dead=true to :failed" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, %{"State" => %{"Dead" => true}}}
      end)

      assert {:ok, %{state: :failed, replicas: 0, health: :none}} = DockerEngine.get_service("x")
    end

    test "maps Restarting=true to :pending" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, %{"State" => %{"Restarting" => true}}}
      end)

      assert {:ok, %{state: :pending}} = DockerEngine.get_service("x")
    end

    test "maps an idle state (none of the flags true) to :stopped" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, %{"State" => %{"Running" => false, "Health" => %{"Status" => "unhealthy"}}}}
      end)

      assert {:ok, svc} = DockerEngine.get_service("x")
      assert svc.state == :stopped
      assert svc.replicas == 0
      assert svc.health == :unhealthy
    end

    test "health defaults to :none when no Health block present" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, %{"State" => %{"Running" => true}}}
      end)

      assert {:ok, %{health: :none}} = DockerEngine.get_service("x")
    end

    test "returns {:error, :not_found} on a 404" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert {:error, :not_found} = DockerEngine.get_service("gone")
    end

    test "propagates other client errors" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerEngine.get_service("x")
    end
  end

  describe "health_check/1" do
    test "running -> {:ok, :healthy}" do
      expect(Homelab.Mocks.DockerClient, :get, fn "/containers/cid/json", _opts ->
        {:ok, %{"State" => %{"Running" => true}}}
      end)

      assert {:ok, :healthy} = DockerEngine.health_check("cid")
    end

    test "not running -> {:ok, :unhealthy}" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, %{"State" => %{"Running" => false}}}
      end)

      assert {:ok, :unhealthy} = DockerEngine.health_check("cid")
    end

    test "propagates a client error" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, :boom}
      end)

      assert {:error, :boom} = DockerEngine.health_check("cid")
    end
  end

  describe "stats/1 — parse_stats + calc_cpu_percent" do
    test "computes CPU%, memory, and summed network bytes" do
      # total_delta = 200-100 = 100; system_delta = 2000-1000 = 1000; cpus = 2
      # cpu% = 100/1000 * 2 * 100 = 20.0
      data = %{
        "cpu_stats" => %{
          "cpu_usage" => %{"total" => 200},
          "system_cpu_usage" => 2000,
          "online_cpus" => 2
        },
        "precpu_stats" => %{
          "cpu_usage" => %{"total" => 100},
          "system_cpu_usage" => 1000
        },
        "memory_stats" => %{"usage" => 1024, "limit" => 4096},
        "networks" => %{
          "eth0" => %{"rx_bytes" => 100, "tx_bytes" => 10},
          "eth1" => %{"rx_bytes" => 5, "tx_bytes" => 1}
        }
      }

      expect(Homelab.Mocks.DockerClient, :get, fn "/containers/cid/stats?stream=false", _opts ->
        {:ok, data}
      end)

      assert {:ok, stats} = DockerEngine.stats("cid")
      assert stats.cpu_percent == 20.0
      assert stats.memory_usage == 1024
      assert stats.memory_limit == 4096
      assert stats.network_rx == 105
      assert stats.network_tx == 11
    end

    test "CPU% is 0.0 when system_delta is not positive" do
      data = %{
        "cpu_stats" => %{
          "cpu_usage" => %{"total" => 200},
          "system_cpu_usage" => 1000,
          "online_cpus" => 4
        },
        "precpu_stats" => %{
          "cpu_usage" => %{"total" => 100},
          "system_cpu_usage" => 1000
        }
      }

      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, data} end)

      assert {:ok, stats} = DockerEngine.stats("cid")
      assert stats.cpu_percent == 0.0
      assert stats.memory_usage == 0
      assert stats.memory_limit == 0
      assert stats.network_rx == 0
      assert stats.network_tx == 0
    end

    test "CPU% is 0.0 when the cpu stats shape is missing entirely" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      assert {:ok, stats} = DockerEngine.stats("cid")
      assert stats.cpu_percent == 0.0
    end

    test "returns {:error, :not_found} on a 404" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert {:error, :not_found} = DockerEngine.stats("gone")
    end

    test "propagates other client errors" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerEngine.stats("cid")
    end
  end

  describe "logs/2" do
    defp log_frame(type, payload),
      do: <<type, 0, 0, 0, byte_size(payload)::32, payload::binary>>

    defp stub_logs(tty?, logs_result) do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/cid/json", _opts -> {:ok, %{"Config" => %{"Tty" => tty?}}}
        "/containers/cid/logs?" <> _query, _opts -> logs_result
      end)
    end

    test "parses multiplexed frames into lines tagged by stream" do
      body = log_frame(1, "hello world!!\nhi\n") <> log_frame(2, "second line!!\n")
      stub_logs(false, {:ok, body})

      assert {:ok,
              [
                %{stream: :stdout, text: "hello world!!"},
                %{stream: :stdout, text: "hi"},
                %{stream: :stderr, text: "second line!!"}
              ]} = DockerEngine.logs("cid")
    end

    test "reads a TTY container's output as raw text" do
      stub_logs(true, {:ok, "a line longer than eight bytes\r\n"})

      assert {:ok, [%{stream: :tty, text: "a line longer than eight bytes"}]} =
               DockerEngine.logs("cid")
    end

    test "honors :tail and :timestamps options in the query string" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/cid/json", _opts ->
          {:ok, %{"Config" => %{"Tty" => false}}}

        path, _opts ->
          assert path ==
                   "/containers/cid/logs?stdout=true&stderr=true&tail=10&timestamps=true"

          {:ok, ""}
      end)

      assert {:ok, []} = DockerEngine.logs("cid", tail: 10, timestamps: true)
    end

    test "fails on a non-binary body" do
      stub_logs(false, {:ok, %{"unexpected" => "shape"}})

      assert {:error, {:unexpected_log_body, %{"unexpected" => "shape"}}} =
               DockerEngine.logs("cid")
    end

    test "fails when inspect does not report the TTY flag" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/containers/cid/json", _opts -> {:ok, %{}} end)

      assert {:error, {:unexpected_inspect_body, %{}}} = DockerEngine.logs("cid")
    end

    test "propagates an inspect error" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/containers/cid/json", _opts ->
        {:error, :boom}
      end)

      assert {:error, :boom} = DockerEngine.logs("cid")
    end

    test "propagates a logs error" do
      stub_logs(false, {:error, :boom})

      assert {:error, :boom} = DockerEngine.logs("cid")
    end
  end

  describe "network create / delete branches (via ensure_network & undeploy)" do
    test "ensure_network treats an existing network (200) as :ok and skips create" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
        "/networks/myapp_net", _opts -> {:ok, %{"Name" => "myapp_net", "Driver" => "bridge"}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        if path == "/networks/create",
          do: send(test_pid, :created_network)

        cond do
          String.starts_with?(path, "/containers/create") -> {:ok, %{"Id" => "id1"}}
          true -> {:ok, %{}}
        end
      end)

      assert {:ok, "id1"} = DockerEngine.deploy(base_spec())
      refute_received :created_network
    end

    test "ensure_network creates the network on a 404 (not_found)" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
        _path, _opts -> {:error, {:not_found, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        cond do
          path == "/networks/create" ->
            send(test_pid, {:created, body})
            {:ok, %{"Id" => "net"}}

          String.starts_with?(path, "/containers/create") ->
            {:ok, %{"Id" => "id1"}}

          true ->
            {:ok, %{}}
        end
      end)

      assert {:ok, "id1"} = DockerEngine.deploy(base_spec())
      assert_received {:created, %{"Name" => "myapp_net", "Driver" => "bridge"}}
    end

    test "ensure_network propagates a non-404 GET error without creating" do
      # pull runs first now, so it must succeed for the flow to reach ensure_network
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn "/networks/create", _body, _opts ->
        flunk("must not attempt to create a network on a non-404 error")
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerEngine.deploy(base_spec())
    end
  end

  describe "list_networks/0" do
    test "maps the /networks response to name/driver/labels" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/networks", _opts ->
        {:ok,
         [
           %{"Name" => "bridge", "Driver" => "bridge", "Labels" => %{}},
           %{"Name" => "homelab-iab-internal", "Driver" => "bridge", "Labels" => %{"a" => "b"}}
         ]}
      end)

      assert {:ok, networks} = DockerEngine.list_networks()

      assert networks == [
               %{name: "bridge", driver: "bridge", labels: %{}},
               %{name: "homelab-iab-internal", driver: "bridge", labels: %{"a" => "b"}}
             ]
    end

    test "propagates an error" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/networks", _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerEngine.list_networks()
    end
  end

  describe "list_volumes/0" do
    test "maps the /volumes response to name/driver/labels" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/volumes", _opts ->
        {:ok,
         %{
           "Volumes" => [
             %{"Name" => "data", "Driver" => "local", "Labels" => %{"k" => "v"}}
           ],
           "Warnings" => nil
         }}
      end)

      assert {:ok, [%{name: "data", driver: "local", labels: %{"k" => "v"}}]} =
               DockerEngine.list_volumes()
    end

    test "returns [] when the daemon reports no volumes" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/volumes", _opts ->
        {:ok, %{"Volumes" => nil}}
      end)

      assert {:ok, []} = DockerEngine.list_volumes()
    end
  end

  describe "behaviour contract" do
    test "declares the Orchestrator behaviour" do
      behaviours = DockerEngine.module_info(:attributes)[:behaviour] || []
      assert Homelab.Behaviours.Orchestrator in behaviours
    end

    test "static identity functions" do
      assert DockerEngine.driver_id() == "docker_engine"
      assert DockerEngine.display_name() == "Docker Engine"
      assert is_binary(DockerEngine.description())
    end
  end
end
