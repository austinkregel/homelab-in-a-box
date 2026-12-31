defmodule Homelab.InfrastructureTest do
  use Homelab.DataCase, async: true

  import Mox

  alias Homelab.Infrastructure

  setup :verify_on_exit!

  # Route this process's Docker client to the mock (no global state mutated).
  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  describe "self_ingress_yaml/2" do
    test "builds a websecure router requesting the wildcard cert, and a service" do
      yaml =
        Infrastructure.self_ingress_yaml("homelab.example.com", "http://homelab-iab:4000",
          acme_ready?: true,
          tls_enforced?: false
        )

      assert yaml =~ "rule: \"Host(`homelab.example.com`)\""
      assert yaml =~ "entryPoints:"
      assert yaml =~ "- websecure"
      assert yaml =~ "certResolver: letsencrypt"
      assert yaml =~ "- main: \"homelab.example.com\""
      # The wildcard MUST be quoted — a bare leading `*` is a YAML alias.
      assert yaml =~ "- \"*.homelab.example.com\""
      assert yaml =~ "- url: \"http://homelab-iab:4000\""
    end

    # The window this exists for: a domain bought this morning. Redirecting to an
    # entrypoint that has no certificate yet makes the control plane unreachable, so
    # until one is issued the plane answers on plain HTTP.
    test "serves a plain web router while HTTPS is not being enforced" do
      yaml =
        Infrastructure.self_ingress_yaml("homelab.example.com", "http://homelab-iab:4000",
          acme_ready?: true,
          tls_enforced?: false
        )

      assert yaml =~ "homelab-http:"
      assert yaml =~ "- web"
      # Both halves present: HTTP now, HTTPS the moment the cert lands.
      assert yaml =~ "- websecure"
    end

    # While ACME is held back Traefik has no `letsencrypt` resolver, so a TLS router would
    # be served with the self-signed default and logged as naming a nonexistent resolver
    # on every reload. The plain router is what serves the plane until then.
    test "omits the TLS router entirely while ACME is held back" do
      yaml =
        Infrastructure.self_ingress_yaml("homelab.example.com", "http://homelab-iab:4000",
          acme_ready?: false,
          tls_enforced?: false
        )

      refute yaml =~ "certResolver"
      refute yaml =~ "- websecure"
      assert yaml =~ "- web"
      # Still routable, or the box is unreachable by name in exactly the window this
      # whole mechanism exists to keep it reachable in.
      assert yaml =~ "- url: \"http://homelab-iab:4000\""
    end

    test "drops the plain router once HTTPS is enforced" do
      yaml =
        Infrastructure.self_ingress_yaml("homelab.example.com", "http://homelab-iab:4000",
          acme_ready?: true,
          tls_enforced?: true
        )

      refute yaml =~ "homelab-http:"
      assert yaml =~ "- websecure"
      assert yaml =~ "certResolver: letsencrypt"
    end
  end

  describe "internal_tls_yaml/0" do
    test "defines the transport the HTTPS-backend label names" do
      yaml = Infrastructure.internal_tls_yaml()

      assert yaml =~ "serversTransports:"
      assert yaml =~ "insecureSkipVerify: true"
    end

    # The label and the definition are two halves of one name, written in two modules. A
    # service naming a transport the file provider does not define is an errored service,
    # so a rename on either side has to fail here rather than in Traefik's log.
    test "the name the labels reference is the name this file defines" do
      transport = Infrastructure.internal_tls_transport()
      assert String.ends_with?(transport, "@file")

      name = String.trim_trailing(transport, "@file")
      assert Infrastructure.internal_tls_yaml() =~ "    #{name}:"
    end
  end

  describe "postgres_tls_yaml/0" do
    # Without the `postgresql` ALPN protocol a Postgres TCP route cannot complete a
    # handshake at all: libpq 17 advertises it, the shared `websecure` entrypoint offers
    # only h2/http1.1, and a TLS server with no overlap rejects the ClientHello. The
    # failure reads as `SSL error: tlsv1 alert no application protocol`, which points at
    # nothing.
    test "names the ALPN protocol a Postgres client advertises" do
      yaml = Infrastructure.postgres_tls_yaml()

      assert yaml =~ "options:"
      assert yaml =~ "alpnProtocols:"
      assert yaml =~ "- postgresql"
    end

    # Same two-halves-of-one-name check the transport above gets: a router naming TLS
    # options the file provider does not define fails at the handshake, in front of
    # whoever is holding a psql prompt.
    test "the name the labels reference is the name this file defines" do
      options = Infrastructure.postgres_tls_options()
      assert String.ends_with?(options, "@file")

      name = String.trim_trailing(options, "@file")
      assert Infrastructure.postgres_tls_yaml() =~ "    #{name}:"
    end
  end

  # async: false would be needed to mutate app env; these two only read the override
  # they set and restore, and no other test in this file touches :containerized.
  describe "containerized?/0" do
    test "an explicit override wins over any inference" do
      Application.put_env(:homelab, :containerized, true)
      on_exit(fn -> Application.delete_env(:homelab, :containerized) end)
      assert Infrastructure.containerized?()

      Application.put_env(:homelab, :containerized, false)
      refute Infrastructure.containerized?()
    end

    # The signal that matters in prod: the daemon writes /.dockerenv into every container
    # it starts. On the machine running this suite there is none, so the inference must
    # come back false rather than defaulting to "assume containerized" — which would make
    # every unconfigured dev box refuse to resolve a storage root.
    test "infers false on a host with no /.dockerenv and a human hostname" do
      Application.delete_env(:homelab, :containerized)
      previous = System.get_env("HOSTNAME")
      System.put_env("HOSTNAME", "workstation.local")

      on_exit(fn ->
        if previous, do: System.put_env("HOSTNAME", previous), else: System.delete_env("HOSTNAME")
      end)

      assert Infrastructure.containerized?() == File.exists?("/.dockerenv")
    end

    test "a container-id-shaped hostname reads as containerized" do
      Application.delete_env(:homelab, :containerized)
      previous = System.get_env("HOSTNAME")
      System.put_env("HOSTNAME", "a1b2c3d4e5f6")

      on_exit(fn ->
        if previous, do: System.put_env("HOSTNAME", previous), else: System.delete_env("HOSTNAME")
      end)

      assert Infrastructure.containerized?()
    end
  end

  describe "available_services/0" do
    test "returns a list of system service templates" do
      services = Infrastructure.available_services()
      assert is_list(services)
      assert length(services) > 0

      keys = Enum.map(services, & &1.key)
      assert "traefik" in keys
      assert "pihole" in keys
    end

    test "each service has key, name, and image" do
      for service <- Infrastructure.available_services() do
        assert Map.has_key?(service, :key)
        assert Map.has_key?(service, :name)
        assert Map.has_key?(service, :image)
        assert is_binary(service.name)
        assert is_binary(service.image)
      end
    end
  end

  describe "provision_service/1" do
    test "returns error for unknown service key" do
      assert {:error, :unknown_service} = Infrastructure.provision_service("nonexistent")
    end
  end

  describe "list_system_services/0 (mocked daemon)" do
    test "parses id/name/image/state and the system role label" do
      expect(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        # Filters by the homelab.system=true label.
        assert path =~ "/containers/json?all=true&filters="
        assert path =~ URI.encode_www_form(Jason.encode!(%{"label" => ["homelab.system=true"]}))

        {:ok,
         [
           %{
             "Id" => "abc123",
             "Names" => ["/homelab-traefik"],
             "Image" => "traefik:v3.6",
             "State" => "running",
             "Labels" => %{
               "homelab.system" => "true",
               "homelab.system.role" => "reverse-proxy"
             }
           },
           %{
             "Id" => "def456",
             "Names" => ["/homelab-pihole"],
             "Image" => "pihole/pihole:latest",
             "State" => "exited",
             "Labels" => %{"homelab.system" => "true"}
           }
         ]}
      end)

      assert {:ok, services} = Infrastructure.list_system_services()

      assert services == [
               %{
                 id: "abc123",
                 name: "homelab-traefik",
                 image: "traefik:v3.6",
                 status: "running",
                 role: "reverse-proxy"
               },
               %{
                 id: "def456",
                 name: "homelab-pihole",
                 image: "pihole/pihole:latest",
                 status: "exited",
                 role: "unknown"
               }
             ]
    end

    test "strips the leading slash off the first container name" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok,
         [
           %{
             "Id" => "x",
             "Names" => ["/homelab-traefik", "/alias"],
             "Image" => "img",
             "State" => "running",
             "Labels" => %{"homelab.system.role" => "reverse-proxy"}
           }
         ]}
      end)

      assert {:ok, [%{name: "homelab-traefik"}]} = Infrastructure.list_system_services()
    end

    test "propagates a client error" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:connection_error, :nope}}
      end)

      assert {:error, {:connection_error, :nope}} = Infrastructure.list_system_services()
    end
  end

  describe "provision_service/1 (mocked daemon)" do
    test "no-op when the container is already running (network exists)" do
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        case path do
          "/networks/homelab-iab-internal" -> {:ok, %{"Name" => "homelab-iab-internal"}}
          "/containers/homelab-pihole/json" -> {:ok, %{"State" => %{"Running" => true}}}
        end
      end)

      assert {:ok, :already_running} = Infrastructure.provision_service("pihole")
    end

    test "creates the network when missing, then provisions" do
      # Network 404 -> create; container already running afterwards.
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        case path do
          "/info" -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
          "/networks/homelab-iab-internal" -> {:error, {:not_found, %{}}}
          "/containers/homelab-pihole/json" -> {:ok, %{"State" => %{"Running" => true}}}
        end
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/create", body, _opts ->
        assert body == %{"Name" => "homelab-iab-internal", "Driver" => "bridge"}
        {:ok, %{"Id" => "net1"}}
      end)

      assert {:ok, :already_running} = Infrastructure.provision_service("pihole")
    end

    test "propagates a network creation failure as :network_create_failed" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
        "/networks/homelab-iab-internal", _opts -> {:error, {:not_found, %{}}}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/create", _body, _opts ->
        {:error, :boom}
      end)

      assert {:error, {:network_create_failed, :boom}} =
               Infrastructure.provision_service("pihole")
    end

    test "404 on container inspect -> pulls image, creates and starts the container" do
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        case path do
          "/networks/homelab-iab-internal" -> {:ok, %{}}
          "/containers/homelab-pihole/json" -> {:error, {:not_found, %{}}}
          "/containers/homelab-pihole-previous/json" -> {:error, {:not_found, %{}}}
        end
      end)

      expect(Homelab.Mocks.DockerClient, :post_stream, fn path, _opts ->
        assert path =~ "/images/create?fromImage="
        :ok
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        case path do
          "/containers/create?name=homelab-pihole" ->
            assert body["Image"] == "pihole/pihole:latest"
            assert body["HostConfig"]["NetworkMode"] == "homelab-iab-internal"
            assert body["HostConfig"]["RestartPolicy"] == %{"Name" => "unless-stopped"}
            {:ok, %{"Id" => "newid"}}

          "/containers/newid/start" ->
            {:ok, %{}}
        end
      end)

      assert {:ok, :started} = Infrastructure.provision_service("pihole")
    end

    test "existing-but-stopped container is started in place" do
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        case path do
          "/networks/homelab-iab-internal" -> {:ok, %{}}
          "/containers/homelab-pihole/json" -> {:ok, %{"State" => %{"Running" => false}}}
        end
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/containers/homelab-pihole/start",
                                                   _body,
                                                   _opts ->
        {:ok, %{}}
      end)

      assert {:ok, :started} = Infrastructure.provision_service("pihole")
    end

    # The stale container `stale` holds the name until it is renamed aside. Every start
    # fails, so its replacement is removed again and the stale one is put back under its
    # name; it does not start either, and both reasons are returned.
    test "start failure on a stale container -> pull, then replace it, keeping it on failure" do
      Process.put(:pihole_name_held, true)

      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        case path do
          "/networks/homelab-iab-internal" ->
            {:ok, %{}}

          "/containers/homelab-pihole/json" ->
            {:ok,
             %{
               "Id" => "stale",
               "State" => %{"Running" => false},
               "HostConfig" => %{"RestartPolicy" => %{"Name" => "unless-stopped"}}
             }}

          "/containers/homelab-pihole-previous/json" ->
            {:error, {:not_found, %{}}}

          "/containers/stale/json" ->
            {:ok, %{"Name" => "/homelab-pihole-previous"}}
        end
      end)

      expect(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/recreated?force=true", _opts ->
        {:ok, %{}}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        case path do
          "/containers/homelab-pihole/start" ->
            {:error, :start_failed}

          "/containers/create?name=homelab-pihole" ->
            if Process.get(:pihole_name_held),
              do: {:error, {:conflict, %{"message" => "name in use"}}},
              else: {:ok, %{"Id" => "recreated"}}

          "/containers/stale/rename?name=homelab-pihole-previous" ->
            Process.delete(:pihole_name_held)
            {:ok, %{}}

          "/containers/recreated/start" ->
            {:error, :start_failed}

          "/containers/stale/start" ->
            {:error, :start_failed}

          _stop_update_or_rename_back ->
            {:ok, %{}}
        end
      end)

      assert {:error,
              {:create_failed, {:previous_not_restored, "stale", :start_failed, :start_failed}}} =
               Infrastructure.provision_service("pihole")
    end
  end

  describe "traefik provider defaults (mocked daemon)" do
    # Traefik dials a backend on the network the workload's own
    # `traefik.docker.network` label names. When that label names a network the
    # container is not attached to, the provider silently falls back to the
    # container's FIRST network -- for a deployment that is its tenant network,
    # which Traefik has no interface on, so the router resolves to an address it
    # cannot reach and the app serves 504s while inspecting as healthy. Pinning
    # the provider default makes that fallback the routing fabric instead.
    test "the docker provider defaults backends to the routing network" do
      stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
        case path do
          "/networks/homelab-iab-internal" -> {:ok, %{}}
          "/networks?filters=" <> _route_networks -> {:ok, []}
          "/containers/homelab-traefik/json" -> {:error, {:not_found, %{}}}
          "/containers/homelab-traefik-previous/json" -> {:error, {:not_found, %{}}}
        end
      end)

      expect(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        case path do
          "/containers/create?name=homelab-traefik" ->
            assert "--providers.docker.network=#{Infrastructure.internal_network()}" in body[
                     "Cmd"
                   ]

            {:ok, %{"Id" => "traefik-id"}}

          "/containers/traefik-id/start" ->
            {:ok, %{}}
        end
      end)

      assert {:ok, :started} = Infrastructure.provision_service("traefik")
    end
  end

  describe "connect_traefik_to_network/1 (mocked daemon)" do
    test "connects when Traefik is not already on the network" do
      expect(Homelab.Mocks.DockerClient, :get, fn "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{
           "Id" => "traefik-id",
           "NetworkSettings" => %{"Networks" => %{"homelab-iab-internal" => %{}}}
         }}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/app-net/connect", body, _opts ->
        assert body == %{"Container" => "traefik-id"}
        {:ok, %{}}
      end)

      assert :ok = Infrastructure.connect_traefik_to_network("app-net")
    end

    test "is idempotent: skips POST when already connected" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok,
         %{
           "Id" => "traefik-id",
           "NetworkSettings" => %{"Networks" => %{"app-net" => %{}}}
         }}
      end)

      # No post expectation -> verify_on_exit! fails if connect is called.
      assert :ok = Infrastructure.connect_traefik_to_network("app-net")
    end

    test "returns :ok when Traefik is not found" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert :ok = Infrastructure.connect_traefik_to_network("app-net")
    end

    test "returns an inspect error, Traefik's networks being unknown" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, :boom}
      end)

      assert {:error, {:traefik_unreadable, :boom}} =
               Infrastructure.connect_traefik_to_network("app-net")
    end
  end

  describe "disconnect_traefik_from_network/1 (mocked daemon)" do
    test "disconnects with Force when currently connected" do
      expect(Homelab.Mocks.DockerClient, :get, fn "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{
           "Id" => "traefik-id",
           "NetworkSettings" => %{"Networks" => %{"app-net" => %{}}}
         }}
      end)

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/app-net/disconnect", body, _opts ->
        assert body == %{"Container" => "traefik-id", "Force" => true}
        {:ok, %{}}
      end)

      assert :ok = Infrastructure.disconnect_traefik_from_network("app-net")
    end

    test "is idempotent: skips POST when not connected" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok,
         %{
           "Id" => "traefik-id",
           "NetworkSettings" => %{"Networks" => %{"homelab-iab-internal" => %{}}}
         }}
      end)

      assert :ok = Infrastructure.disconnect_traefik_from_network("app-net")
    end

    test "returns :ok when Traefik is not found" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert :ok = Infrastructure.disconnect_traefik_from_network("app-net")
    end
  end

  describe "traefik_networks/0 (mocked daemon)" do
    test "returns the list of connected network names" do
      expect(Homelab.Mocks.DockerClient, :get, fn "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{
           "NetworkSettings" => %{
             "Networks" => %{"homelab-iab-internal" => %{}, "app-net" => %{}}
           }
         }}
      end)

      networks = Infrastructure.traefik_networks()
      assert Enum.sort(networks) == ["app-net", "homelab-iab-internal"]
    end

    test "returns [] on error" do
      expect(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:error, {:not_found, %{}}}
      end)

      assert [] = Infrastructure.traefik_networks()
    end
  end
end
