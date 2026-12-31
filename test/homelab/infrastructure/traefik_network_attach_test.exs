defmodule Homelab.Infrastructure.TraefikNetworkAttachTest do
  @moduledoc """
  Attaching Traefik to a network, and detaching it, reports what the daemon did.

  Traefik reaches a routed app on the app's route network, so a Traefik that is not
  on that network routes nowhere: the route fails while HIAB reports the proxy ensured.
  The daemon's answers (Engine 27.5, API 1.47) do not separate "already in the state
  asked for" from a failure by status: a container already on the network answers 403
  `endpoint with name … already exists in network …`, one not on it answers a disconnect
  with 500 `container … is not connected to network …`, and a network that does not
  exist answers a connect with 404 and a disconnect with that same 500. So after a
  refused call Traefik's own networks are read again, and that is the answer.
  """

  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Infrastructure

  @moduletag :capture_log

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  @net "homelab_tenant_acme"

  defp traefik_on(networks) do
    {:ok,
     %{
       "Id" => "traefik-id",
       "NetworkSettings" => %{"Networks" => Map.new(networks, &{&1, %{}})}
     }}
  end

  # Traefik's networks as each successive inspect reads them.
  defp inspects(reads) do
    {:ok, agent} = Agent.start_link(fn -> reads end)

    stub(Homelab.Mocks.DockerClient, :get, fn "/containers/homelab-traefik/json", _opts ->
      Agent.get_and_update(agent, fn
        [read] -> {read, [read]}
        [read | rest] -> {read, rest}
      end)
    end)
  end

  defp tcp_routed do
    insert(:deployment,
      tenant: insert(:tenant, slug: "acme"),
      tcp_routes: [%{"host" => "db.example.com", "port" => 5432}]
    )
  end

  describe "connect_traefik_to_network/1" do
    test "a connect the daemon refuses is returned, Traefik being off the network" do
      inspects([traefik_on(["homelab-iab-internal"])])
      refusal = {:not_found, %{"message" => "network #{@net} not found"}}

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/" <> @net <> "/connect",
                                                   %{"Container" => "traefik-id"},
                                                   _opts ->
        {:error, refusal}
      end)

      assert {:error, {:traefik_not_connected, @net, ^refusal}} =
               Infrastructure.connect_traefik_to_network(@net)
    end

    test "'already exists' is success once Traefik is read back on the network" do
      inspects([traefik_on(["homelab-iab-internal"]), traefik_on(["homelab-iab-internal", @net])])

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/" <> @net <> "/connect", _, _ ->
        {:error,
         {:http_error, 403,
          %{"message" => "endpoint with name homelab-traefik already exists in network #{@net}"}}}
      end)

      assert :ok = Infrastructure.connect_traefik_to_network(@net)
    end

    test "a Traefik that cannot be read is an error" do
      inspects([{:error, {:connection_error, :econnrefused}}])

      assert {:error, {:traefik_unreadable, {:connection_error, :econnrefused}}} =
               Infrastructure.connect_traefik_to_network(@net)
    end
  end

  describe "disconnect_traefik_from_network/1" do
    test "'not connected' is success once Traefik is read back off the network" do
      inspects([traefik_on(["homelab-iab-internal", @net]), traefik_on(["homelab-iab-internal"])])

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/" <> @net <> "/disconnect",
                                                   %{"Container" => "traefik-id", "Force" => true},
                                                   _opts ->
        {:error,
         {:http_error, 500,
          %{"message" => "container traefik-id is not connected to network #{@net}"}}}
      end)

      assert :ok = Infrastructure.disconnect_traefik_from_network(@net)
    end

    test "a disconnect the daemon refuses is returned, Traefik still being on the network" do
      inspects([traefik_on(["homelab-iab-internal", @net])])
      refusal = {:http_error, 500, %{"message" => "context deadline exceeded"}}

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/" <> @net <> "/disconnect", _, _ ->
        {:error, refusal}
      end)

      assert {:error, {:traefik_not_disconnected, @net, ^refusal}} =
               Infrastructure.disconnect_traefik_from_network(@net)
    end

    test "a Traefik that cannot be read is an error" do
      inspects([{:error, {:connection_error, :econnrefused}}])

      assert {:error, {:traefik_unreadable, {:connection_error, :econnrefused}}} =
               Infrastructure.disconnect_traefik_from_network(@net)
    end
  end

  describe "ensure_traefik/0" do
    setup do
      prev_token = System.get_env("TRAEFIK_DNS_API_TOKEN")
      System.put_env("TRAEFIK_DNS_API_TOKEN", "cf-token-xyz")
      prev_url = Application.get_env(:homelab, :self_service_url)
      Application.put_env(:homelab, :self_service_url, "http://homelab-iab:4000")

      on_exit(fn ->
        if prev_token,
          do: System.put_env("TRAEFIK_DNS_API_TOKEN", prev_token),
          else: System.delete_env("TRAEFIK_DNS_API_TOKEN")

        if prev_url,
          do: Application.put_env(:homelab, :self_service_url, prev_url),
          else: Application.delete_env(:homelab, :self_service_url)
      end)
    end

    test "a Traefik started but kept off a TCP route's network is that error" do
      net = "homelab_route_#{tcp_routed().id}"

      # No Traefik until it is created; from then on, one on the ingress network only.
      {:ok, created} = Agent.start_link(fn -> false end)
      refusal = {:not_found, %{"message" => "network #{net} not found"}}

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

        "/containers/homelab-traefik/json", _opts ->
          if Agent.get(created, & &1),
            do: traefik_on([Infrastructure.internal_network()]),
            else: {:error, {:not_found, %{}}}

        "/containers/traefik-id/json", _opts ->
          {:ok, %{"State" => %{"Running" => true}}}

        "/networks?filters=" <> _route_networks, _opts ->
          {:ok, [%{"Name" => net}]}

        "/networks/" <> name, _opts ->
          {:ok, %{"Name" => name}}

        _path, _opts ->
          {:error, {:not_found, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
      stub(Homelab.Mocks.DockerClient, :upload_archive, fn _name, _path, _tar -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/containers/create?name=homelab-traefik", _body, _opts ->
          Agent.update(created, fn _ -> true end)
          {:ok, %{"Id" => "traefik-id"}}

        "/containers/traefik-id/start", _body, _opts ->
          {:ok, %{}}

        "/networks/" <> _connect, %{"Container" => "traefik-id"}, _opts ->
          {:error, refusal}
      end)

      assert {:error,
              {:traefik_networks_not_synced, [{^net, {:traefik_not_connected, ^net, ^refusal}}]}} =
               Infrastructure.ensure_traefik()
    end
  end

  describe "Registry.ensure_registry_proxy/0" do
    setup do
      prev = Application.get_env(:homelab, :base_domain)
      Application.put_env(:homelab, :base_domain, "example.com")

      on_exit(fn ->
        if prev,
          do: Application.put_env(:homelab, :base_domain, prev),
          else: Application.delete_env(:homelab, :base_domain)
      end)
    end

    test "a mirror Traefik cannot reach is an error, not started" do
      internal = Infrastructure.internal_network()
      refusal = {:http_error, 500, %{"message" => "context deadline exceeded"}}

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/homelab-traefik/json", _opts -> traefik_on(["bridge"])
        "/containers/homelab-registry-proxy-previous/json", _opts -> {:error, {:not_found, %{}}}
        "/networks/" <> _, _opts -> {:ok, %{"Name" => internal}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn
        "/containers/create?name=homelab-registry-proxy", _body, _opts ->
          {:ok, %{"Id" => "proxy"}}

        "/containers/proxy/start", _body, _opts ->
          {:ok, %{}}

        "/networks/" <> _, %{"Container" => "traefik-id"}, _opts ->
          {:error, refusal}
      end)

      assert {:error, {:traefik_not_connected, ^internal, ^refusal}} =
               Homelab.Infrastructure.Registry.ensure_registry_proxy()
    end
  end

  # A database with a TCP route that was created before route networks existed: its
  # running container's label still names its space's network.
  describe "sync_traefik_tenant_networks/0" do
    setup do
      deployment = tcp_routed()
      {:ok, deployment} = Homelab.Deployments.update_deployment(deployment, %{external_id: "db"})
      %{deployment: deployment}
    end

    defp running_with(network) do
      stub(Homelab.Mocks.Orchestrator, :get_service, fn "db" ->
        {:ok, %{id: "db", labels: %{"traefik.docker.network" => network}}}
      end)
    end

    test "returns the space networks Traefik could not join" do
      running_with(@net)
      inspects([traefik_on(["homelab-iab-internal"])])
      refusal = {:not_found, %{"message" => "network #{@net} not found"}}

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/" <> @net <> "/connect", _, _ ->
        {:error, refusal}
      end)

      assert {:error,
              {:traefik_networks_not_synced, [{@net, {:traefik_not_connected, @net, ^refusal}}]}} =
               Infrastructure.sync_traefik_tenant_networks()
    end

    test "takes Traefik off the space's network once the database has its route network", ctx do
      running_with("homelab_route_#{ctx.deployment.id}")

      inspects([traefik_on(["homelab-iab-internal", @net])])

      expect(Homelab.Mocks.DockerClient, :post, fn "/networks/" <> @net <> "/disconnect", _, _ ->
        {:ok, %{}}
      end)

      assert :ok = Infrastructure.sync_traefik_tenant_networks()
    end

    test "keeps Traefik on the space's network, and says so, when the label is unreadable" do
      stub(Homelab.Mocks.Orchestrator, :get_service, fn "db" -> {:error, :timeout} end)
      inspects([traefik_on(["homelab-iab-internal", @net])])

      # No disconnect is expected: Mox fails the test on one.
      assert {:error,
              {:traefik_networks_not_synced, [{@net, {:workload_unreadable, _id, :timeout}}]}} =
               Infrastructure.sync_traefik_tenant_networks()
    end
  end
end
