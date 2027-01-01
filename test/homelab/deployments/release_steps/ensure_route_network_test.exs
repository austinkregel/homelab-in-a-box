defmodule Homelab.Deployments.ReleaseSteps.EnsureRouteNetworkTest do
  @moduledoc """
  A release makes an app's route network and puts Traefik on it before it touches a
  container, and stops there, saying why, when it cannot.
  """

  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{NetworkRange, ReleaseRunner, Releases}
  alias Homelab.Docker.{HostRoutesStub, Network}

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    on_exit(fn -> Application.delete_env(:homelab, :ingress_proxy_ensurer) end)
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    test = self()

    stub(Homelab.Mocks.Orchestrator, :pull, fn %{image: image} -> {:ok, "sha256:" <> image} end)

    stub(Homelab.Mocks.Orchestrator, :deploy, fn spec ->
      send(test, {:event, {:deploy, spec.routing_networks}})
      {:ok, "new"}
    end)

    stub(Homelab.Mocks.Orchestrator, :get_service, fn id ->
      {:ok, %{id: id, state: :running, health: :healthy, labels: %{}}}
    end)

    stub(Homelab.Mocks.Orchestrator, :publish, fn _id, _network -> :ok end)

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

    app =
      insert(:deployment,
        app_template:
          insert(:app_template,
            exposure_mode: :public,
            required_env: [],
            volumes: [],
            ports: [%{"internal" => 8080, "role" => "web"}]
          ),
        domain: "blog.example.com",
        status: :running,
        external_id: "old"
      )

    %{app: app, network: "homelab_route_#{app.id}"}
  end

  # A plain daemon with no route network yet, and Traefik on the system network only.
  # `answers` gives what a create and a connect say.
  defp daemon(answers) do
    test = self()
    {:ok, made} = Agent.start_link(fn -> false end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts ->
        {:error, {:http_error, 503, %{"message" => "This node is not a swarm manager."}}}

      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

      "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{
           "Id" => "traefik-id",
           "NetworkSettings" => %{"Networks" => %{"homelab-iab-internal" => %{}}}
         }}

      "/networks/homelab_route_" <> _ = path, _opts ->
        if Agent.get(made, & &1),
          do: {:ok, %{"Name" => path, "Driver" => "bridge"}},
          else: {:error, {:not_found, %{}}}

      "/networks", _opts ->
        {:ok, [%{"Name" => "host", "IPAM" => %{"Config" => nil}}]}

      _path, _opts ->
        {:error, {:not_found, %{}}}
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn
      "/networks/create", %{"Name" => name}, _opts ->
        send(test, {:event, {:create, name}})
        answer = Keyword.get(answers, :create, {:ok, %{}})
        Agent.update(made, fn _ -> match?({:ok, _}, answer) end)
        answer

      "/networks/" <> rest, %{"Container" => "traefik-id"}, _opts ->
        send(test, {:event, {:traefik, rest}})
        Keyword.get(answers, :connect, {:ok, %{}})
    end)
  end

  defp events do
    receive do
      {:event, event} -> [event | events()]
    after
      0 -> []
    end
  end

  defp run(app) do
    {:ok, release} = Deployments.reconverge_release(app)
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  test "the network is there, with Traefik on it, before the app's container starts", ctx do
    daemon([])
    run(ctx.app)

    network = ctx.network
    connect = network <> "/connect"
    assert [{:create, ^network}, {:traefik, ^connect}, {:deploy, [^network]} | _] = events()
  end

  test "with no address left, the release says what has them and how to change that", ctx do
    daemon([])
    HostRoutesStub.stage("172.16.0.0/14 via 192.168.1.2 dev eth0")
    release = run(ctx.app)

    assert release.status == :rolled_back
    assert release.error_message =~ "172.16.0.0/14 via 192.168.1.2 dev eth0"
    assert release.error_message =~ NetworkRange.doc_url()

    # The app is as it was: nothing was made, deployed or put on another network.
    assert events() == []
    app = Deployments.get_deployment!(ctx.app.id)
    assert {app.external_id, app.status} == {"old", :running}
  end

  defp failure(release) do
    step = Enum.find(release.steps, &(&1.type == :ensure_route_network))
    assert step.status == :failed
    step.resource_handle["failure"]
  end

  # `RouteMove` decides by it whether the other apps can be moved.
  test "the step records whether it failed for want of addresses, and whose they are", ctx do
    HostRoutesStub.stage("172.16.0.0/14 via 192.168.1.2 dev eth0")
    daemon([])
    assert failure(run(ctx.app)) == "range"

    HostRoutesStub.stage(fn -> {:error, {:no_answer_within, 30_000}} end)
    assert failure(run(ctx.app)) == "range"

    HostRoutesStub.stage("")
    daemon(connect: {:error, {:http_error, 500, %{"message" => "context deadline exceeded"}}})
    assert failure(run(ctx.app)) == nil
  end

  test "a Traefik that cannot join the network fails the release with that reason", ctx do
    daemon(connect: {:error, {:http_error, 500, %{"message" => "context deadline exceeded"}}})
    release = run(ctx.app)

    assert release.status == :rolled_back
    assert release.error_message =~ "traefik_not_connected"
    assert release.error_message =~ "context deadline exceeded"

    refute Enum.any?(events(), &match?({:deploy, _}, &1))
    app = Deployments.get_deployment!(ctx.app.id)
    assert {app.external_id, app.status} == {"old", :running}
  end

  for {name, url} <- [range: NetworkRange.doc_url(), pools: Network.address_pools_doc()] do
    test "the page the message about the #{name} names has that section" do
      assert_section(unquote(url))
    end
  end

  defp assert_section(url) do
    [_url, page, anchor] = Regex.run(~r{/blob/main/(docs/.+\.md)#(.+)$}, url)

    headings =
      for "#" <> heading <- page |> File.read!() |> String.split("\n") do
        heading
        |> String.trim_leading("#")
        |> String.trim()
        |> String.downcase()
        |> String.replace(~r/[^a-z0-9 -]/, "")
        |> String.replace(" ", "-")
      end

    assert anchor in headings
  end
end
