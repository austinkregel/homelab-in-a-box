defmodule Homelab.Orchestrators.DockerSwarmTest do
  @moduledoc """
  Unit tests for the DockerSwarm orchestrator.

  The `(mocked daemon)` describe blocks drive every request/response branch
  against canned JSON through the `Homelab.Docker.Client` test seam: the façade
  dispatches to the module in `Process.get(:docker_client)`, so each test points
  it at `Homelab.Mocks.DockerClient` for *its own process only* (no global state,
  keeps `async: true`).

  The `:integration`-tagged tests talk to a real Swarm manager over TCP, at the URL in
  `HOMELAB_TEST_DOCKER_URL` (see `Homelab.SwarmTestDaemon`). They are excluded by
  default; `mix test --include integration` runs them, and fails them if the variable
  is not set.
  """

  use ExUnit.Case, async: true

  import Mox

  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.SwarmDouble

  setup :verify_on_exit!

  setup context do
    if context[:integration], do: Homelab.SwarmTestDaemon.use!(), else: use_mock()
  end

  # Route this process's Docker client to the mock (no global state mutated).
  defp use_mock do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  describe "list_networks/0 and list_volumes/0 (mocked daemon)" do
    test "list_networks maps the response to name/driver/labels" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/networks", _opts ->
        {:ok, [%{"Name" => "ingress", "Driver" => "overlay", "Labels" => %{}}]}
      end)

      assert {:ok, [%{name: "ingress", driver: "overlay", labels: %{}}]} =
               DockerSwarm.list_networks()
    end

    test "list_volumes maps the response and tolerates a nil list" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/volumes", _opts ->
        {:ok, %{"Volumes" => [%{"Name" => "vol1", "Driver" => "local", "Labels" => %{}}]}}
      end)

      assert {:ok, [%{name: "vol1", driver: "local", labels: %{}}]} = DockerSwarm.list_volumes()

      stub(Homelab.Mocks.DockerClient, :get, fn "/volumes", _opts ->
        {:ok, %{"Volumes" => nil}}
      end)

      assert {:ok, []} = DockerSwarm.list_volumes()
    end
  end

  # --- Payload Builder Tests (test indirectly through deploy) ---

  describe "deploy/1" do
    @tag :integration
    test "sends correct service create payload to Docker API" do
      spec = build_spec()

      assert {:ok, service_id} = DockerSwarm.deploy(spec)
      assert is_binary(service_id)
      assert :ok = DockerSwarm.undeploy(service_id)
    end
  end

  describe "how an update swaps tasks" do
    # The old and new task mount the same data, so they never run at the same time,
    # whatever the workload: a healthcheck does not make two writers on one volume safe.
    test "every service stops the old task before starting the new one" do
      healthchecked = Map.put(build_spec(), :health_check, %{"Test" => ["CMD-SHELL", "true"]})
      datastore = Map.put(healthchecked, :service_mode, true)
      plain = Map.put(build_spec(), :health_check, nil)

      for spec <- [healthchecked, datastore, plain] do
        assert %{"Order" => "stop-first", "Parallelism" => 1} = update_config_for(spec)
      end
    end

    # The deploy waits for Swarm's verdict and fails on a rollback, so a rolled-back
    # update cannot pass for a successful deploy.
    test "a failed update rolls back to the previous spec, stopping the failed task first" do
      spec = Map.put(build_spec(), :health_check, %{"Test" => ["CMD-SHELL", "true"]})

      assert %{"FailureAction" => "rollback"} = update_config_for(spec)

      assert %{"Order" => "stop-first", "Parallelism" => 1, "FailureAction" => "pause"} =
               create_body_for(spec)["RollbackConfig"]
    end
  end

  describe "undeploy/1" do
    @tag :integration
    test "removes a service by ID" do
      spec = build_spec("integration-undeploy-test")

      assert {:ok, service_id} = DockerSwarm.deploy(spec)
      assert :ok == DockerSwarm.undeploy(service_id)
      assert {:error, :not_found} = DockerSwarm.get_service(service_id)
    end

    @tag :integration
    test "returns :ok for nonexistent service" do
      assert :ok == DockerSwarm.undeploy("nonexistent-service-12345")
    end
  end

  describe "list_services/0" do
    @tag :integration
    test "returns list of homelab-managed services" do
      assert {:ok, services} = DockerSwarm.list_services()
      assert is_list(services)

      Enum.each(services, fn svc ->
        assert Map.has_key?(svc, :id)
        assert Map.has_key?(svc, :name)
        assert Map.has_key?(svc, :state)
        assert Map.has_key?(svc, :labels)
        assert svc.labels["homelab.managed"] == "true"
      end)
    end
  end

  describe "get_service/1" do
    @tag :integration
    test "returns service status for existing service" do
      spec = build_spec("integration-get-test")

      assert {:ok, service_id} = DockerSwarm.deploy(spec)
      assert {:ok, status} = DockerSwarm.get_service(service_id)
      assert status.id == service_id
      assert status.name == spec.service_name
      assert :ok = DockerSwarm.undeploy(service_id)
    end

    @tag :integration
    test "returns error for nonexistent service" do
      assert {:error, :not_found} = DockerSwarm.get_service("nonexistent-12345")
    end
  end

  describe "health_check/1" do
    @tag :integration
    test "checks task health for a service" do
      spec = build_spec("integration-health-test")

      assert {:ok, service_id} = DockerSwarm.deploy(spec)
      # Just after creation, tasks might not be running yet
      assert {:ok, status} = DockerSwarm.health_check(service_id)
      assert status in [:healthy, :unhealthy]
      assert :ok = DockerSwarm.undeploy(service_id)
    end
  end

  describe "logs/2" do
    @tag :integration
    test "fetches service logs" do
      spec = build_spec("integration-logs-test")

      assert {:ok, service_id} = DockerSwarm.deploy(spec)
      # A service whose task has not started yet has no output, and an empty
      # log is still a list, so this does not wait for the task.
      assert {:ok, logs} = DockerSwarm.logs(service_id, tail: 10)
      assert is_list(logs)
      assert :ok = DockerSwarm.undeploy(service_id)
    end
  end

  # --- Unit Tests (no Docker required) ---

  describe "service spec conversion" do
    test "env_to_list converts map to KEY=VALUE format" do
      # We test this through the payload structure that deploy would send.
      # Since deploy needs Docker, we test the structure building logic indirectly.
      spec = build_spec()

      # Verify our test spec has the right shape
      assert spec.service_name == "homelab_test_tenant_test_app"
      assert spec.image == "nginx:alpine"
      assert spec.env == %{"PORT" => "8080", "NODE_ENV" => "production"}
      assert spec.replicas == 1
      assert spec.memory_limit == 268_435_456
      assert spec.cpu_limit == 512_000_000
      assert spec.labels["homelab.managed"] == "true"
      assert spec.labels["homelab.tenant"] == "test-tenant"
    end

    test "spec includes all required fields" do
      spec = build_spec()

      required_keys = [
        :service_name,
        :image,
        :env,
        :volumes,
        :network,
        :labels,
        :replicas,
        :memory_limit,
        :cpu_limit,
        :tenant_id,
        :deployment_id
      ]

      Enum.each(required_keys, fn key ->
        assert Map.has_key?(spec, key), "missing key: #{key}"
      end)
    end

    test "volumes include source, target, and type" do
      spec = build_spec()

      Enum.each(spec.volumes, fn vol ->
        assert Map.has_key?(vol, :source)
        assert Map.has_key?(vol, :target)
        assert Map.has_key?(vol, :type)
      end)
    end

    test "labels include homelab.managed marker" do
      spec = build_spec()
      assert spec.labels["homelab.managed"] == "true"
    end
  end

  # --- Mocked daemon tests (no Docker required) ---

  describe "deploy/1 (mocked daemon)" do
    # deploy/1 now ensures every network in the payload exists before
    # /services/create: Swarm never creates one implicitly, and it rejects a local
    # bridge outright. Default the daemon to swarm-active with the networks already
    # present as overlays; the tests below that care re-stub :get themselves.
    setup do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

        "/networks/" <> _, _opts ->
          {:ok, %{"Driver" => "overlay"}}
      end)

      :ok
    end

    test "pulls the image, POSTs /services/create, and returns the new ID" do
      spec = build_spec()

      expect(Homelab.Mocks.DockerClient, :post_stream, fn path, opts ->
        assert path == "/images/create?fromImage=#{URI.encode(spec.image)}"
        SwarmDouble.pull().(path, opts)
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", body, _opts ->
        # Body carries the translated service spec, its image pinned to what was pulled.
        assert body["Name"] == spec.service_name
        assert body["Labels"] == spec.labels

        assert get_in(body, ["TaskTemplate", "ContainerSpec", "Image"]) ==
                 spec.image <> "@" <> SwarmDouble.digest()

        assert get_in(body, ["TaskTemplate", "ContainerSpec", "Env"]) |> Enum.sort() ==
                 ["NODE_ENV=production", "PORT=8080"]

        assert get_in(body, ["TaskTemplate", "Resources", "Limits", "MemoryBytes"]) ==
                 spec.memory_limit

        assert get_in(body, ["TaskTemplate", "Resources", "Limits", "NanoCPUs"]) == spec.cpu_limit
        assert get_in(body, ["Mode", "Replicated", "Replicas"]) == spec.replicas

        # Bind mounts derived from the volumes list.
        [mount] = get_in(body, ["TaskTemplate", "ContainerSpec", "Mounts"])
        assert mount["Source"] == "/data/tenants/test/app/data"
        assert mount["Target"] == "/data"
        assert mount["Type"] == "bind"

        {:ok, %{"ID" => "svc_abc123"}}
      end)

      assert {:ok, "svc_abc123"} = DockerSwarm.deploy(spec)
    end

    test "sets ContainerSpec User when the spec carries one (adopted uid:gid)" do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", body, _opts ->
        send(test_pid, {:create_body, body})
        {:ok, %{"ID" => "svc1"}}
      end)

      spec = Map.put(build_spec(), :user, "999:999")
      assert {:ok, "svc1"} = DockerSwarm.deploy(spec)

      assert_received {:create_body, body}
      assert get_in(body, ["TaskTemplate", "ContainerSpec", "User"]) == "999:999"
    end

    test "publishes each port under its own transport, defaulting a protocol-less port to tcp" do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", body, _opts ->
        send(test_pid, {:create_body, body})
        {:ok, %{"ID" => "svc1"}}
      end)

      spec =
        Map.put(build_spec(), :ports, [
          %{internal: 27900, external: 27900, protocol: "udp"},
          %{internal: 18710, external: 18710, protocol: "tcp"},
          # Specs built before UDP support carry no :protocol at all.
          %{internal: 18715, external: 18715}
        ])

      assert {:ok, "svc1"} = DockerSwarm.deploy(spec)
      assert_received {:create_body, body}

      assert get_in(body, ["EndpointSpec", "Ports"]) == [
               %{
                 "Protocol" => "udp",
                 "TargetPort" => 27900,
                 "PublishedPort" => 27900,
                 "PublishMode" => "ingress"
               },
               %{
                 "Protocol" => "tcp",
                 "TargetPort" => 18710,
                 "PublishedPort" => 18710,
                 "PublishMode" => "ingress"
               },
               %{
                 "Protocol" => "tcp",
                 "TargetPort" => 18715,
                 "PublishedPort" => 18715,
                 "PublishMode" => "ingress"
               }
             ]
    end

    test "identity labels land on the TASK CONTAINER, routing labels do not" do
      # Every consumer of these reads containers: `list_services/0` filters on
      # `homelab.managed=true` and the orphan sweep reads `homelab.tenant`/`homelab.app`
      # off a container. Service-only labels made a Swarm workload invisible to all of it —
      # the reconciler failed a perfectly healthy deployment with "Container not found",
      # and after an orchestrator switch there was nothing left to match it back by.
      #
      # traefik.* stays OFF the container: Traefik skips a workload that carries both
      # providers' labels, so copying them here would un-route every Swarm service.
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", body, _opts ->
        send(test_pid, {:create_body, body})
        {:ok, %{"ID" => "svc1"}}
      end)

      labels = %{
        "homelab.managed" => "true",
        "homelab.tenant" => "home",
        "homelab.app" => "plex",
        "homelab.deployment_id" => "42",
        "traefik.enable" => "true",
        "traefik.swarm.network" => "homelab-iab-internal"
      }

      assert {:ok, "svc1"} = DockerSwarm.deploy(Map.put(build_spec(), :labels, labels))

      assert_received {:create_body, body}
      container_labels = get_in(body, ["TaskTemplate", "ContainerSpec", "Labels"])

      assert container_labels == %{
               "homelab.managed" => "true",
               "homelab.tenant" => "home",
               "homelab.app" => "plex",
               "homelab.deployment_id" => "42"
             }

      # The service still carries the full set, routing included.
      assert body["Labels"] == labels
    end

    test "capabilities and sysctls use Swarm's OWN ContainerSpec names, not the Engine's" do
      # `CapabilityAdd`/`CapabilityDrop`, not `CapAdd`/`CapDrop`. Swarm silently ignores
      # an unrecognised ContainerSpec key, so the wrong name is a service that starts
      # without the permission it asked for.
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", body, _opts ->
        send(test_pid, {:create_body, body})
        {:ok, %{"ID" => "svc1"}}
      end)

      spec =
        build_spec()
        |> Map.put(:capabilities_add, ["NET_ADMIN"])
        |> Map.put(:capabilities_drop, ["ALL"])
        |> Map.put(:sysctls, %{"net.ipv4.conf.all.src_valid_mark" => "1"})

      assert {:ok, "svc1"} = DockerSwarm.deploy(spec)

      assert_received {:create_body, body}
      container_spec = get_in(body, ["TaskTemplate", "ContainerSpec"])

      assert container_spec["CapabilityAdd"] == ["NET_ADMIN"]
      assert container_spec["CapabilityDrop"] == ["ALL"]
      assert container_spec["Sysctls"] == %{"net.ipv4.conf.all.src_valid_mark" => "1"}
      refute Map.has_key?(container_spec, "CapAdd")
    end

    # The Engine driver has asserted this by name for a long time; Swarm had no
    # equivalent test and quietly did the opposite, joining ingress on `service_mode` as
    # well as `traefik.enable`. "Internal only" placed the container on the network
    # Traefik and every other tenant's routed workload share.
    test "an Internal-only datastore is NOT attached to the shared ingress network" do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", body, _opts ->
        send(test_pid, {:create_body, body})
        {:ok, %{"ID" => "svc1"}}
      end)

      spec =
        build_spec()
        |> Map.put(:service_mode, true)
        |> Map.put(:labels, %{"homelab.managed" => "true"})

      assert {:ok, "svc1"} = DockerSwarm.deploy(spec)

      assert_received {:create_body, body}
      targets = get_in(body, ["TaskTemplate", "Networks"]) |> Enum.map(& &1["Target"])

      assert spec.network in targets
      refute "homelab-iab-internal" in targets
    end

    test "a ROUTED workload still joins ingress" do
      test_pid = self()
      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", body, _opts ->
        send(test_pid, {:create_body, body})
        {:ok, %{"ID" => "svc1"}}
      end)

      spec = Map.put(build_spec(), :routing_networks, ["homelab-iab-internal"])

      assert {:ok, "svc1"} = DockerSwarm.deploy(spec)

      assert_received {:create_body, body}
      targets = get_in(body, ["TaskTemplate", "Networks"]) |> Enum.map(& &1["Target"])

      assert "homelab-iab-internal" in targets
    end

    test "a device request is REFUSED before the pull, not dropped" do
      # ServiceSpec has no device field at all. A service created without the device it
      # asked for STARTS and only fails later from inside the app ("cannot open
      # /dev/net/tun"), which reads as an app bug rather than a platform one.
      spec =
        Map.put(build_spec(), :devices, [
          %{
            "host_path" => "/dev/net/tun",
            "container_path" => "/dev/net/tun",
            "permissions" => "rwm"
          }
        ])

      assert {:error, {:unsupported_on_swarm, :devices, paths}} = DockerSwarm.deploy(spec)
      assert paths =~ "/dev/net/tun"
    end

    test "falls back to a lowercase id key when ID is absent" do
      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", _body, _opts ->
        {:ok, %{"id" => "lower_id"}}
      end)

      assert {:ok, "lower_id"} = DockerSwarm.deploy(build_spec())
    end

    test "a conflict whose in-place update fails propagates the error" do
      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

        "/networks/" <> _, _opts ->
          {:ok, %{"Driver" => "overlay"}}

        # The service conflicted on create but cannot be inspected — converging is
        # impossible, so the deploy must fail rather than report a phantom success.
        "/services/" <> _, _opts ->
          {:error, {:not_found, %{}}}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", _body, _opts ->
        {:error, {:conflict, %{}}}
      end)

      assert {:error, {:not_found, _}} = DockerSwarm.deploy(build_spec())
    end

    test "propagates a non-conflict create error" do
      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", _body, _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerSwarm.deploy(build_spec())
    end

    test "short-circuits with {:pull_failed, ...} when the image pull fails" do
      spec = build_spec()

      # ...and the daemon does not already hold the image.
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/images/" <> _rest, _opts -> {:error, {:not_found, "no such image"}}
        _path, _opts -> {:ok, %{}}
      end)

      expect(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts ->
        {:error, :nope}
      end)

      # No /services/create POST should happen when the pull fails.
      assert {:error, {:pull_failed, image, :nope}} = DockerSwarm.deploy(spec)
      assert image == spec.image
    end

    test "a spec with no policy keeps the historical on-failure/3" do
      assert %{"Condition" => "on-failure", "MaxAttempts" => 3} = restart_policy_for(build_spec())
    end

    test "always and unless-stopped both become Swarm's `any`" do
      # Swarm has no unless-stopped: stopping a service there means scaling it to zero
      # or removing it, which the manager honours without a restart condition.
      assert %{"Condition" => "any"} = restart_policy_for(policy_spec("always"))
      assert %{"Condition" => "any"} = restart_policy_for(policy_spec("unless-stopped"))
    end

    test "`no` becomes Swarm's `none`, with no attempt cap to state" do
      assert restart_policy_for(policy_spec("no")) == %{"Condition" => "none"}
    end

    test "a :registry image fails hard even when the daemon holds it locally" do
      # A version bump whose new tag will not pull must not quietly keep running the
      # old image and report the release as successful.
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> {:error, :nope} end)

      assert {:error, {:pull_failed, _image, :nope}} =
               DockerSwarm.deploy(build_spec() |> Map.put(:image_source, :registry))
    end

    test "a pull failure is survivable for a :host_only image the daemon already holds" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> {:error, :nope} end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/services/create", _body, _opts -> {:ok, %{"ID" => "svc123"}}
        _path, _body, _opts -> {:ok, %{}}
      end)

      assert {:ok, "svc123"} =
               DockerSwarm.deploy(build_spec() |> Map.put(:image_source, :host_only))
    end

    test "a spec that does not declare an image source fails closed" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> {:error, :nope} end)

      assert {:error, {:pull_failed, _image, :nope}} = DockerSwarm.deploy(build_spec())
    end

    test "routing network is added when the spec names one" do
      spec =
        build_spec()
        |> Map.put(:routing_networks, ["homelab-iab-internal"])

      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", body, _opts ->
        targets =
          get_in(body, ["TaskTemplate", "Networks"]) |> Enum.map(& &1["Target"])

        assert spec.network in targets
        assert "homelab-iab-internal" in targets
        {:ok, %{"ID" => "svc_net"}}
      end)

      assert {:ok, "svc_net"} = DockerSwarm.deploy(spec)
    end

    # A task in the host's namespace has no endpoint on any overlay, so `host` is the
    # only network it can name — and `host` is predefined, so nothing is created for it.
    test "a host-network service attaches to `host` and to nothing else" do
      spec =
        build_spec()
        |> Map.put(:host_network, true)
        |> Map.put(:network, "host")
        |> Map.put(:network_aliases, ["mysql"])
        |> Map.put(:routing_networks, ["homelab-iab-internal"])

      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      expect(Homelab.Mocks.DockerClient, :post, fn "/services/create", body, _opts ->
        assert get_in(body, ["TaskTemplate", "Networks"]) == [%{"Target" => "host"}]
        {:ok, %{"ID" => "svc_host"}}
      end)

      assert {:ok, "svc_host"} = DockerSwarm.deploy(spec)
    end

    test "never tries to create the predefined host network" do
      test_pid = self()

      spec = build_spec() |> Map.put(:host_network, true) |> Map.put(:network, "host")

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        send(test_pid, {:get, path})
        {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/networks/create", body, _opts ->
          flunk("must not create a predefined network: #{inspect(body)}")

        "/services/create", _body, _opts ->
          {:ok, %{"ID" => "svc"}}
      end)

      assert {:ok, "svc"} = DockerSwarm.deploy(spec)
      refute_received {:get, "/networks/host"}
    end

    test "creates every missing network as an ATTACHABLE OVERLAY before creating the service" do
      test_pid = self()

      spec = build_spec() |> Map.put(:routing_networks, ["homelab-iab-internal"])

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

        "/networks/" <> _, _opts ->
          {:error, {:not_found, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/networks/create", body, _opts ->
          send(test_pid, {:created, body})
          {:ok, %{"Id" => "net"}}

        "/services/create", _body, _opts ->
          send(test_pid, :service_created)
          {:ok, %{"ID" => "svc"}}
      end)

      assert {:ok, "svc"} = DockerSwarm.deploy(spec)

      # A bridge here is exactly what the daemon rejects with
      # "cannot be used with services"; attachable is what lets the standalone
      # Traefik container /networks/connect to it afterwards.
      for network <- [spec.network, "homelab-iab-internal"] do
        assert_received {:created,
                         %{"Name" => ^network, "Driver" => "overlay", "Attachable" => true}}
      end

      assert_received :service_created
    end

    test "refuses to deploy onto a pre-existing BRIDGE network that still has containers on it" do
      spec = build_spec()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

        "/networks/" <> _, _opts ->
          {:ok, %{"Driver" => "bridge", "Containers" => %{"abc" => %{"Name" => "legacy-app"}}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      # Recreating would disconnect a running container, so the deploy stops instead.
      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        flunk("must not remove a network in use: #{path}")
      end)

      assert {:error, {:network_driver_mismatch, network, "bridge", "overlay", ["legacy-app"]}} =
               DockerSwarm.deploy(spec)

      assert network == spec.network
    end

    test "an existing service is UPDATED in place, not failed with :already_exists" do
      test_pid = self()
      spec = build_spec() |> put_in([:labels, "traefik.enable"], "true")

      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

        "/networks/" <> _, _opts ->
          {:ok, %{"Driver" => "overlay"}}

        "/services/" <> _, _opts ->
          {:ok,
           %{
             "ID" => "svc_existing",
             "Version" => %{"Index" => 11},
             "PreviousSpec" => %{},
             "UpdateStatus" => completed_status()
           }}

        "/tasks?" <> _, _opts ->
          {:ok, [running_task()]}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/services/create", _body, _opts ->
          {:error, {:conflict, %{"message" => "name conflicts with an existing object"}}}

        "/services/" <> rest, body, _opts ->
          send(test_pid, {:updated, rest, body})
          {:ok, %{}}
      end)

      # Converges instead of bailing out — this is what makes the deploy step re-runnable.
      assert {:ok, "svc_existing"} = DockerSwarm.deploy(spec)

      assert_received {:updated, path, body}
      assert path =~ "/update?version=11"

      # And it must carry the CURRENT spec: a redeploy exists to change something, and
      # the labels are precisely what a Traefik-label fix needs rewritten.
      assert body["Labels"] == spec.labels

      assert get_in(body, ["TaskTemplate", "ContainerSpec", "Image"]) ==
               spec.image <> "@" <> SwarmDouble.digest()
    end

    test "recreates a leftover EMPTY bridge network as an overlay" do
      test_pid = self()
      spec = build_spec()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

        "/networks/" <> _, _opts ->
          {:ok, %{"Driver" => "bridge", "Containers" => %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        send(test_pid, {:deleted, path})
        {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/networks/create", body, _opts ->
          send(test_pid, {:created, body})
          {:ok, %{"Id" => "net"}}

        "/services/create", _body, _opts ->
          {:ok, %{"ID" => "svc"}}
      end)

      assert {:ok, "svc"} = DockerSwarm.deploy(spec)

      network = spec.network
      assert_received {:deleted, "/networks/" <> ^network}
      assert_received {:created, %{"Name" => ^network, "Driver" => "overlay"}}
    end
  end

  describe "undeploy/1 (mocked daemon)" do
    test "DELETEs the service and returns :ok" do
      expect(Homelab.Mocks.DockerClient, :delete, fn "/services/svc1", _opts ->
        {:ok, %{}}
      end)

      assert :ok = DockerSwarm.undeploy("svc1")
    end

    test "treats a not-found as :ok (idempotent)" do
      expect(Homelab.Mocks.DockerClient, :delete, fn _path, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert :ok = DockerSwarm.undeploy("gone")
    end

    test "propagates any other delete error" do
      expect(Homelab.Mocks.DockerClient, :delete, fn _path, _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerSwarm.undeploy("svc1")
    end
  end

  describe "update/2 (mocked daemon)" do
    test "GETs the current version then POSTs /update?version=<index>" do
      spec = build_spec()

      stub(Homelab.Mocks.DockerClient, :get, fn "/services/svc1", _opts ->
        {:ok, %{"ID" => "svc1", "Version" => %{"Index" => 42}}}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        assert path == "/services/svc1/update?version=42"
        assert body["Name"] == spec.service_name
        {:ok, %{}}
      end)

      assert :ok = DockerSwarm.update("svc1", spec)
    end

    test "propagates an update POST error" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, %{"ID" => "svc1", "Version" => %{"Index" => 1}}}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn _path, _body, _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerSwarm.update("svc1", build_spec())
    end

    test "propagates the GET error and never POSTs" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert {:error, {:not_found, %{}}} = DockerSwarm.update("gone", build_spec())
    end
  end

  describe "restart/1 (mocked daemon)" do
    test "increments ForceUpdate and POSTs the existing Spec at the current version" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services/svc1", _opts ->
          {:ok,
           %{
             "ID" => "svc1",
             "UpdateStatus" => completed_status(),
             "PreviousSpec" => %{},
             "Version" => %{"Index" => 7},
             "Spec" => %{
               "Name" => "svc1",
               "TaskTemplate" => %{"ForceUpdate" => 2}
             }
           }}

        "/tasks?" <> _, _opts ->
          {:ok, [running_task()]}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        assert path == "/services/svc1/update?version=7"
        assert get_in(body, ["TaskTemplate", "ForceUpdate"]) == 3
        {:ok, %{}}
      end)

      assert :ok = DockerSwarm.restart("svc1")
    end

    test "defaults ForceUpdate to 1 when none is present" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/tasks?" <> _, _opts ->
          {:ok, [running_task()]}

        _path, _opts ->
          {:ok,
           %{
             "ID" => "svc1",
             "UpdateStatus" => completed_status(),
             "PreviousSpec" => %{},
             "Version" => %{"Index" => 1},
             "Spec" => %{"Name" => "svc1", "TaskTemplate" => %{}}
           }}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn _path, body, _opts ->
        assert get_in(body, ["TaskTemplate", "ForceUpdate"]) == 1
        {:ok, %{}}
      end)

      assert :ok = DockerSwarm.restart("svc1")
    end
  end

  describe "list_services/0 (mocked daemon)" do
    test "filters by homelab.managed and parses each service status" do
      filters = Jason.encode!(%{"label" => ["homelab.managed=true"]})

      tasks_filters = Jason.encode!(%{"service" => ["svc1"]})

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services?" <> _ = path, _opts ->
          assert path == "/services?filters=#{URI.encode(filters)}"

          {:ok,
           [
             %{
               "ID" => "svc1",
               "Spec" => %{
                 "Name" => "app-one",
                 "Labels" => %{"homelab.managed" => "true"},
                 "Mode" => %{"Replicated" => %{"Replicas" => 3}},
                 "TaskTemplate" => %{"ContainerSpec" => %{"Image" => "nginx:alpine"}}
               }
             }
           ]}

        "/tasks?" <> _ = path, _opts ->
          assert path == "/tasks?filters=#{URI.encode(tasks_filters)}"
          {:ok, [Map.put(task("running"), "ServiceID", "svc1")]}
      end)

      assert {:ok, [svc]} = DockerSwarm.list_services()
      assert svc.id == "svc1"
      assert svc.name == "app-one"
      assert svc.replicas == 3
      assert svc.image == "nginx:alpine"
      assert svc.labels == %{"homelab.managed" => "true"}
      assert svc.health == :healthy
      assert svc.state == :running
    end

    test "defaults replicas to 1 and image to \"\" when fields are absent" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services?" <> _, _opts -> {:ok, [%{"ID" => "svc2", "Spec" => %{"Name" => "bare"}}]}
        "/tasks?" <> _, _opts -> {:ok, []}
      end)

      assert {:ok, [svc]} = DockerSwarm.list_services()
      assert svc.replicas == 1
      assert svc.image == ""
      assert svc.labels == %{}
    end

    test "propagates a client error" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:connection_error, :nope}}
      end)

      assert {:error, {:connection_error, :nope}} = DockerSwarm.list_services()
    end
  end

  # Health comes from the service's TASKS, which is the only place Swarm reports it.
  #
  # `get_service/1` hardcoded `health: :none`, and `AwaitHealth.ready?/2` requires
  # `:healthy` whenever the template declares a healthcheck — so under Swarm that gate
  # could never pass. Every healthchecked deploy timed out after 120s and rolled back,
  # on the orchestrator this instance actually runs.
  #
  # Swarm holds a task in `starting` until the container's own healthcheck passes and
  # only then promotes it to `running`, so "a task is running" IS the healthcheck result.
  defp task(state, desired \\ "running", created_at \\ "2026-12-17T20:00:00Z") do
    %{
      "ID" => "task-#{state}-#{created_at}",
      "CreatedAt" => created_at,
      "DesiredState" => desired,
      "Status" => %{"State" => state}
    }
  end

  # An update Swarm completed, and the task it started on the new spec, running.
  defp completed_status,
    do: %{
      "State" => "completed",
      "Message" => "update completed",
      "StartedAt" => "2026-12-17T20:00:00Z"
    }

  defp running_task, do: Map.put(task("running", "running", "2026-12-17T20:00:01Z"), "Slot", 1)

  defp daemon(service, tasks) do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services/" <> _, _opts -> {:ok, service}
      "/tasks?" <> _, _opts -> {:ok, tasks}
    end)
  end

  describe "get_service/1 health derived from tasks" do
    test "a running task means healthy — Swarm only promotes past its healthcheck" do
      daemon(%{"ID" => "svc1", "Spec" => %{"Name" => "app"}}, [task("running")])

      assert {:ok, %{health: :healthy, state: :running}} = DockerSwarm.get_service("svc1")
    end

    test "still coming up is :starting, not :unhealthy — the gate must keep waiting" do
      daemon(%{"ID" => "svc1", "Spec" => %{}}, [task("preparing"), task("starting")])

      assert {:ok, %{health: :starting}} = DockerSwarm.get_service("svc1")
    end

    test "a crash-looping service is unhealthy and NOT running" do
      daemon(%{"ID" => "svc1", "Spec" => %{}}, [
        task("failed", "shutdown", "2026-12-17T20:00:00Z"),
        task("rejected", "shutdown", "2026-12-17T20:00:05Z")
      ])

      assert {:ok, %{health: :unhealthy, state: :failed}} = DockerSwarm.get_service("svc1")
    end

    test "no tasks at all is :none, and :pending: Swarm has not created them yet" do
      daemon(%{"ID" => "svc1", "Spec" => %{}}, [])

      assert {:ok, %{health: :none, state: :pending}} = DockerSwarm.get_service("svc1")
    end

    # A daemon that will not answer for tasks must not be reported as healthy, nor as
    # anything else: the tasks are the only place Swarm says what runs.
    test "an unreachable tasks endpoint fails the lookup with the reason" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services/" <> _, _opts -> {:ok, %{"ID" => "svc1", "Spec" => %{}}}
        "/tasks?" <> _, _opts -> {:error, :boom}
      end)

      assert {:error, :boom} = DockerSwarm.get_service("svc1")
    end
  end

  describe "get_service/1 (mocked daemon)" do
    test "parses a running service" do
      daemon(%{"ID" => "svc1", "Spec" => %{"Name" => "running-app"}}, [task("running")])

      assert {:ok, status} = DockerSwarm.get_service("svc1")
      assert status.id == "svc1"
      assert status.name == "running-app"
      assert status.state == :running
      # Was `:none`, hardcoded. Swarm does surface this; nothing was asking.
      assert status.health == :healthy
    end

    test "infers :pending from UpdateStatus.State == \"updating\"" do
      daemon(
        %{"ID" => "svc1", "Spec" => %{}, "UpdateStatus" => %{"State" => "updating"}},
        [task("running")]
      )

      assert {:ok, %{state: :pending}} = DockerSwarm.get_service("svc1")
    end

    # A rolled-back update leaves the previous spec in place; its tasks say whether it is
    # up. The update failing is the deploy's failure, not the running service's.
    test "after a rollback, the previous version's running task means :running" do
      daemon(
        %{"ID" => "svc1", "Spec" => %{}, "UpdateStatus" => %{"State" => "rollback_completed"}},
        [task("running")]
      )

      assert {:ok, %{state: :running, health: :healthy}} = DockerSwarm.get_service("svc1")
    end

    test "after a rollback, a previous version that keeps failing is :failed" do
      daemon(
        %{"ID" => "svc1", "Spec" => %{}, "UpdateStatus" => %{"State" => "rollback_completed"}},
        [task("failed", "shutdown")]
      )

      assert {:ok, %{state: :failed}} = DockerSwarm.get_service("svc1")
    end

    test "an unrecognized UpdateStatus.State falls back to :running" do
      daemon(
        %{"ID" => "svc1", "Spec" => %{}, "UpdateStatus" => %{"State" => "completed"}},
        [task("running")]
      )

      assert {:ok, %{state: :running}} = DockerSwarm.get_service("svc1")
    end

    test "maps not-found to {:error, :not_found}" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert {:error, :not_found} = DockerSwarm.get_service("gone")
    end

    test "propagates any other error" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:http_error, 500, %{}}}
      end)

      assert {:error, {:http_error, 500, %{}}} = DockerSwarm.get_service("svc1")
    end
  end

  describe "health_check/1 (mocked daemon)" do
    test "filters tasks by service and desired-state, healthy when all running" do
      filters = Jason.encode!(%{"service" => ["svc1"], "desired-state" => ["running"]})

      expect(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        assert path == "/tasks?filters=#{URI.encode(filters)}"

        {:ok,
         [
           %{"Status" => %{"State" => "running"}},
           %{"Status" => %{"State" => "running"}}
         ]}
      end)

      assert {:ok, :healthy} = DockerSwarm.health_check("svc1")
    end

    test "unhealthy when any task is not running" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok,
         [
           %{"Status" => %{"State" => "running"}},
           %{"Status" => %{"State" => "failed"}}
         ]}
      end)

      assert {:ok, :unhealthy} = DockerSwarm.health_check("svc1")
    end

    test "unhealthy when there are no tasks at all" do
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, []} end)
      assert {:ok, :unhealthy} = DockerSwarm.health_check("svc1")
    end

    test "propagates a client error" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:connection_error, :nope}}
      end)

      assert {:error, {:connection_error, :nope}} = DockerSwarm.health_check("svc1")
    end
  end

  describe "stats/1 (mocked daemon)" do
    test "finds the running container's ID then parses its stats" do
      tasks_filter = Jason.encode!(%{"service" => ["svc1"], "desired-state" => ["running"]})

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        cond do
          path == "/tasks?filters=#{URI.encode(tasks_filter)}" ->
            {:ok,
             [
               # A non-running task is skipped in favor of the running one.
               %{"Status" => %{"State" => "starting"}},
               %{
                 "Status" => %{
                   "State" => "running",
                   "ContainerStatus" => %{"ContainerID" => "cid_xyz"}
                 }
               }
             ]}

          path == "/containers/cid_xyz/stats?stream=false" ->
            {:ok,
             %{
               "cpu_stats" => %{
                 "cpu_usage" => %{"total" => 200},
                 "system_cpu_usage" => 1000,
                 "online_cpus" => 2
               },
               "precpu_stats" => %{
                 "cpu_usage" => %{"total" => 100},
                 "system_cpu_usage" => 500
               },
               "memory_stats" => %{"usage" => 1024, "limit" => 4096},
               "networks" => %{
                 "eth0" => %{"rx_bytes" => 10, "tx_bytes" => 20},
                 "eth1" => %{"rx_bytes" => 5, "tx_bytes" => 7}
               }
             }}

          true ->
            flunk("unexpected path: #{path}")
        end
      end)

      assert {:ok, stats} = DockerSwarm.stats("svc1")
      # total_delta=100, system_delta=500, cpus=2 -> 100/500*2*100 = 40.0
      assert stats.cpu_percent == 40.0
      assert stats.memory_usage == 1024
      assert stats.memory_limit == 4096
      assert stats.network_rx == 15
      assert stats.network_tx == 27
    end

    test "cpu_percent is 0.0 when system_delta is not positive" do
      tasks_filter = Jason.encode!(%{"service" => ["svc1"], "desired-state" => ["running"]})

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        cond do
          path == "/tasks?filters=#{URI.encode(tasks_filter)}" ->
            {:ok,
             [
               %{
                 "Status" => %{
                   "State" => "running",
                   "ContainerStatus" => %{"ContainerID" => "cid"}
                 }
               }
             ]}

          path == "/containers/cid/stats?stream=false" ->
            {:ok,
             %{
               "cpu_stats" => %{
                 "cpu_usage" => %{"total" => 10},
                 "system_cpu_usage" => 100,
                 "online_cpus" => 1
               },
               "precpu_stats" => %{
                 "cpu_usage" => %{"total" => 5},
                 "system_cpu_usage" => 100
               }
             }}

          true ->
            flunk("unexpected path: #{path}")
        end
      end)

      assert {:ok, stats} = DockerSwarm.stats("svc1")
      assert stats.cpu_percent == 0.0
      # Missing memory/network maps default to 0.
      assert stats.memory_usage == 0
      assert stats.memory_limit == 0
      assert stats.network_rx == 0
      assert stats.network_tx == 0
    end

    test "errors with :no_running_container when no task is running" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, [%{"Status" => %{"State" => "pending"}}]}
      end)

      assert {:error, :no_running_container} = DockerSwarm.stats("svc1")
    end

    test "errors with :no_container_id when the running task lacks a container id" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, [%{"Status" => %{"State" => "running", "ContainerStatus" => %{}}}]}
      end)

      assert {:error, :no_container_id} = DockerSwarm.stats("svc1")
    end

    test "propagates a tasks-lookup error" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:connection_error, :nope}}
      end)

      assert {:error, {:connection_error, :nope}} = DockerSwarm.stats("svc1")
    end
  end

  describe "logs/2 (mocked daemon)" do
    defp log_frame(type, payload),
      do: <<type, 0, 0, 0, byte_size(payload)::32, payload::binary>>

    # Swarm omits `TTY` from the spec when it is false.
    defp stub_logs(container_spec, logs_result) do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services/svc1", _opts ->
          {:ok, %{"Spec" => %{"TaskTemplate" => %{"ContainerSpec" => container_spec}}}}

        "/services/svc1/logs?" <> _query, _opts ->
          logs_result
      end)
    end

    test "requests the right path and parses frames into lines tagged by stream" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services/svc1", _opts ->
          {:ok, %{"Spec" => %{"TaskTemplate" => %{"ContainerSpec" => %{}}}}}

        path, _opts ->
          assert path ==
                   "/services/svc1/logs?stdout=true&stderr=true&tail=10&timestamps=false"

          {:ok, log_frame(1, "hello\nx\n") <> log_frame(2, "world\n")}
      end)

      assert {:ok,
              [
                %{stream: :stdout, text: "hello"},
                %{stream: :stdout, text: "x"},
                %{stream: :stderr, text: "world"}
              ]} = DockerSwarm.logs("svc1", tail: 10)
    end

    test "reads a TTY service's output as raw text" do
      stub_logs(%{"TTY" => true}, {:ok, "a line longer than eight bytes\r\n"})

      assert {:ok, [%{stream: :tty, text: "a line longer than eight bytes"}]} =
               DockerSwarm.logs("svc1")
    end

    test "honors the :timestamps option and default tail of 100" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services/svc1", _opts ->
          {:ok, %{"Spec" => %{"TaskTemplate" => %{"ContainerSpec" => %{}}}}}

        path, _opts ->
          assert path ==
                   "/services/svc1/logs?stdout=true&stderr=true&tail=100&timestamps=true"

          {:ok, ""}
      end)

      assert {:ok, []} = DockerSwarm.logs("svc1", timestamps: true)
    end

    test "fails on a non-binary body" do
      stub_logs(%{}, {:ok, %{"k" => "v"}})

      assert {:error, {:unexpected_log_body, %{"k" => "v"}}} = DockerSwarm.logs("svc1")
    end

    test "fails when the service has no container spec" do
      stub(Homelab.Mocks.DockerClient, :get, fn "/services/svc1", _opts -> {:ok, %{}} end)

      assert {:error, {:unexpected_inspect_body, %{}}} = DockerSwarm.logs("svc1")
    end

    test "propagates a client error" do
      stub_logs(%{}, {:error, {:http_error, 500, %{}}})

      assert {:error, {:http_error, 500, %{}}} = DockerSwarm.logs("svc1")
    end
  end

  # --- Helpers ---

  defp policy_spec(policy), do: Map.put(build_spec(), :restart_policy, policy)

  defp restart_policy_for(spec),
    do: get_in(create_body_for(spec), ["TaskTemplate", "RestartPolicy"])

  defp update_config_for(spec), do: create_body_for(spec)["UpdateConfig"]

  defp create_body_for(spec) do
    test_pid = self()
    stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:ok, %{}} end)
    stub(Homelab.Mocks.DockerClient, :post_stream, SwarmDouble.pull())

    stub(Homelab.Mocks.DockerClient, :post, fn
      "/services/create", body, _opts ->
        send(test_pid, {:create_body, body})
        {:ok, %{"ID" => "svc123"}}

      _path, _body, _opts ->
        {:ok, %{}}
    end)

    assert {:ok, "svc123"} = DockerSwarm.deploy(spec)
    assert_received {:create_body, body}
    body
  end

  defp build_spec(suffix \\ "test") do
    %{
      service_name: "homelab_test_tenant_test_app",
      image: "nginx:alpine",
      env: %{"PORT" => "8080", "NODE_ENV" => "production"},
      volumes: [
        %{source: "/data/tenants/test/app/data", target: "/data", type: "bind"}
      ],
      network: "homelab_tenant_test",
      ports: [],
      labels: %{
        "homelab.managed" => "true",
        "homelab.tenant" => "test-tenant",
        "homelab.app" => "test-app-#{suffix}",
        "homelab.deployment_id" => "1"
      },
      replicas: 1,
      memory_limit: 268_435_456,
      cpu_limit: 512_000_000,
      tenant_id: "1",
      deployment_id: "1"
    }
  end
end
