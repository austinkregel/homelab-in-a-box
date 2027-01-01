defmodule Homelab.Deployments.RouteNetworkTest do
  @moduledoc """
  A routed app's own network with Traefik: which deployments have one, and how it is made,
  kept and removed (`RouteNetwork`, `Infrastructure.sync_traefik_route_networks/0`).
  """

  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.RouteNetwork
  alias Homelab.Infrastructure

  @moduletag :capture_log

  setup :verify_on_exit!

  # A daemon with Traefik on the system network and on every network in `networks`, a map of
  # network name => names of the other containers on it, running or stopped.
  defp daemon(networks) do
    {:ok, daemon} =
      Agent.start_link(fn ->
        Map.new(networks, fn {net, on} -> {net, ["homelab-traefik" | on]} end)
      end)

    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    stub(Homelab.Mocks.DockerClient, :get, fn path, _opts -> answer(path, networks(daemon)) end)

    stub(Homelab.Mocks.DockerClient, :post, fn
      "/networks/create", %{"Name" => net, "Driver" => "bridge"}, _opts ->
        Agent.update(daemon, &Map.put(&1, net, []))
        {:ok, %{}}

      "/networks/" <> rest, %{"Container" => "traefik-id"}, _opts ->
        [net, action] = String.split(rest, "/")
        Agent.update(daemon, &Map.update!(&1, net, fn names -> move_traefik(action, names) end))
        {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn "/networks/" <> net, _opts ->
      Agent.update(daemon, &Map.delete(&1, net))
      {:ok, %{}}
    end)

    daemon
  end

  defp answer("/info", _networks), do: {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

  defp answer("/containers/homelab-traefik/json", networks) do
    on = for {net, names} <- networks, "homelab-traefik" in names, into: %{}, do: {net, %{}}
    {:ok, %{"Id" => "traefik-id", "NetworkSettings" => %{"Networks" => on}}}
  end

  defp answer("/networks", networks),
    do: {:ok, Enum.map(networks, fn {net, _names} -> %{"Name" => net} end)}

  defp answer("/networks?filters=" <> _, networks),
    do: {:ok, Enum.map(networks, fn {net, _names} -> %{"Name" => net} end)}

  defp answer("/containers/json?all=true&filters=" <> filters, networks) do
    %{"network" => [net]} = filters |> URI.decode_www_form() |> Jason.decode!()
    {:ok, Enum.map(networks[net] || [], &%{"Names" => ["/" <> &1]})}
  end

  defp answer("/networks/" <> net, networks) when is_map_key(networks, net),
    do: {:ok, %{"Name" => net, "Driver" => "bridge"}}

  defp answer("/networks/" <> _net, _networks), do: {:error, {:not_found, %{}}}

  defp move_traefik("connect", names), do: ["homelab-traefik" | names]
  defp move_traefik("disconnect", names), do: names -- ["homelab-traefik"]

  defp networks(daemon), do: Agent.get(daemon, & &1)

  defp routed(attrs \\ []) do
    insert(
      :deployment,
      Keyword.merge([app_template: insert(:app_template, exposure_mode: :public)], attrs)
    )
  end

  describe "which deployments have one" do
    test "a domain, a TCP route, and a donor whose child has a route" do
      http = routed()

      tcp =
        routed(
          domain: nil,
          app_template: insert(:app_template, exposure_mode: :service),
          tcp_routes: [%{"host" => "db.example.com", "port" => 5432}]
        )

      donor = routed(domain: nil, external_id: "vpn")
      _child = routed(network_parent_id: donor.id, tenant: donor.tenant)

      _no_route = routed(domain: nil)

      _internal =
        routed(app_template: insert(:app_template, exposure_mode: :service))

      _on_the_host = routed(app_template: insert(:app_template, exposure_mode: :host_network))

      assert Enum.map(Deployments.list_route_carriers(), & &1.id) == [http.id, tcp.id, donor.id]
    end

    test "it is named after the deployment's id" do
      deployment = routed()

      assert RouteNetwork.name(deployment) == "homelab_route_#{deployment.id}"
      assert RouteNetwork.route_network?(RouteNetwork.name(deployment))
      refute RouteNetwork.route_network?(Infrastructure.internal_network())
      refute RouteNetwork.route_network?("homelab_tenant_media")
    end
  end

  describe "prepare/1" do
    test "makes the network and puts Traefik on it" do
      daemon = daemon(%{})

      assert :ok = RouteNetwork.prepare("homelab_route_7")
      assert networks(daemon) == %{"homelab_route_7" => ["homelab-traefik"]}
    end
  end

  describe "sync_traefik_route_networks/0" do
    test "keeps the networks deployments route over and removes the others" do
      deployment = routed()
      wanted = RouteNetwork.name(deployment)
      daemon = daemon(%{wanted => ["the-app"], "homelab_route_0" => []})

      assert :ok = Infrastructure.sync_traefik_route_networks()
      assert networks(daemon) == %{wanted => ["homelab-traefik", "the-app"]}
    end

    test "puts Traefik back on a network a deployment routes over" do
      wanted = RouteNetwork.name(routed())
      daemon = daemon(%{wanted => ["the-app"]})
      Agent.update(daemon, fn _ -> %{wanted => ["the-app"]} end)

      assert :ok = Infrastructure.sync_traefik_route_networks()
      assert networks(daemon) == %{wanted => ["homelab-traefik", "the-app"]}
    end

    # `the-app` may be stopped: Docker cannot start it again once the network is gone.
    test "a network no route wants that still holds a container is reported and kept" do
      daemon = daemon(%{"homelab_route_0" => ["the-app"]})

      assert {:error,
              {:traefik_networks_not_synced,
               [
                 {"homelab_route_0", {:network_in_use, "homelab_route_0", ["the-app"]}}
               ]}} = Infrastructure.sync_traefik_route_networks()

      # Traefik is off it: nothing routes there.
      assert networks(daemon) == %{"homelab_route_0" => ["the-app"]}
    end
  end

  describe "deleting an app" do
    test "removes its network once its container is gone" do
      deployment = routed(external_id: "app-1", status: :running)
      daemon = daemon(%{RouteNetwork.name(deployment) => ["the-app"]})

      expect(Homelab.Mocks.Orchestrator, :undeploy, fn "app-1" ->
        Agent.update(daemon, fn networks ->
          Map.new(networks, fn {net, names} -> {net, names -- ["the-app"]} end)
        end)

        :ok
      end)

      assert {:ok, _} = Deployments.destroy_deployment(deployment)
      assert networks(daemon) == %{}
    end
  end
end
