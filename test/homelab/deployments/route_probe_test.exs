defmodule Homelab.Deployments.RouteProbeTest do
  @moduledoc """
  A route works when Traefik sends its traffic onto the deployment's route network and
  something answers there.
  """
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments.RouteProbe
  alias Homelab.Infrastructure.TraefikAccessStub

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    stub(Homelab.Mocks.DockerClient, :get, fn "/networks/homelab_route_" <> _, _opts ->
      {:ok, %{"IPAM" => %{"Config" => [%{"Subnet" => "10.9.4.0/24"}]}}}
    end)

    stage(%{})
    :ok
  end

  # The check of a move that found `deployment` up and every route of it answering.
  defp check(deployment, before \\ []) do
    answer = if Keyword.get(before, :answered, true), do: {:ok, before[:status]}, else: :none
    up = Keyword.get(before, :up, [deployment.id])
    routes = RouteProbe.routes(deployment)

    labels =
      Map.new(routes, &{"traefik.#{&1.protocol}.routers.#{&1.name}.rule", &1.host})

    stub(Homelab.Mocks.Orchestrator, :get_service, fn _id -> {:ok, %{labels: labels}} end)

    RouteProbe.check(deployment, %{
      "up" => up,
      "routes" => Enum.map(routes, &RouteProbe.dump(&1, answer))
    })
  end

  defp stage(answers) do
    TraefikAccessStub.stage(
      Map.merge(
        %{
          backends: fn _protocol, _name -> {:ok, ["10.9.4.3"]} end,
          reach: fn _host -> {:ok, %{status: 200, served_by: :app}} end,
          hold_open: fn _host -> :ok end
        },
        answers
      )
    )
  end

  defp routed(attrs \\ []) do
    insert(
      :deployment,
      Keyword.merge(
        [
          app_template: insert(:app_template, exposure_mode: :public),
          domain: "app.example.com"
        ],
        attrs
      )
    )
  end

  test "an app that answers over its route network" do
    assert check(routed()) == {:ok, ["app.example.com"]}
  end

  test "every answer of the app's own counts for one that did no better before" do
    for before <- [401, 500], status <- [302, 401, 404, 500, 503] do
      stage(%{reach: fn _host -> {:ok, %{status: status, served_by: :app}} end})
      assert {:ok, _hosts} = check(routed(), status: before), "#{before} #{status}"
    end
  end

  test "an app that answered well before has to do so again" do
    for before <- [200, 302], status <- [200, 204, 301, 400, 401, 403, 404, 500, 503] do
      stage(%{reach: fn _host -> {:ok, %{status: status, served_by: :app}} end})
      result = check(routed(), status: before)

      if status < 400 do
        assert result == {:ok, ["app.example.com"]}
      else
        assert {:error, message} = result
        assert message =~ "answered #{before} before the move and #{status} after it"
        assert message =~ "deploy the app to move it with the new answer"
      end
    end
  end

  test "Traefik's 502 and 504, HIAB's hold page and no answer do not" do
    for answer <- [
          {:ok, %{status: 502, served_by: :app}},
          {:ok, %{status: 504, served_by: :app}},
          {:ok, %{status: 502, served_by: :hold}},
          {:error, :timeout}
        ] do
      stage(%{reach: fn _host -> answer end})
      assert {:error, message} = check(routed())
      assert message =~ "app.example.com"
    end
  end

  describe "a 404" do
    defp not_found, do: {:ok, %{status: 404, served_by: :app}}

    test "is Traefik's own when it does not serve the route" do
      stage(%{
        reach: fn _host -> not_found() end,
        router?: fn "app-example-com" -> {:ok, false} end
      })

      assert check(routed()) ==
               {:error, "Traefik has no route for app.example.com that works yet."}
    end

    # The route came between the first answer and the look at it.
    test "is asked for again when Traefik serves the route" do
      asked = :atomics.new(1, [])

      stage(%{
        reach: fn _host ->
          if :atomics.add_get(asked, 1, 1) == 1,
            do: not_found(),
            else: {:ok, %{status: 502, served_by: :app}}
        end
      })

      assert {:error, message} = check(routed())
      assert message =~ "(502)"
    end

    test "is nobody's when Traefik does not say whether it serves the route" do
      stage(%{
        reach: fn _host -> not_found() end,
        router?: fn _name -> {:error, :timeout} end
      })

      assert {:error, message} = check(routed())
      assert message =~ "could not be asked about app.example.com"
    end
  end

  test "an address outside the route network is not the app's, whatever answers" do
    for address <- ["10.9.5.3", "10.8.4.3", "gitea"] do
      stage(%{backends: fn _protocol, _name -> {:ok, [address]} end})
      assert {:error, message} = check(routed())
      assert message =~ address
      assert message =~ "10.9.4.0/24"
    end
  end

  test "a route Traefik has not read yet, or has no container for" do
    for answer <- [{:error, :no_route}, {:ok, []}] do
      stage(%{backends: fn _protocol, _name -> answer end})
      assert {:error, message} = check(routed())
      assert message =~ "yet"
    end
  end

  test "a route that got no answer before only has to be sent to the route network" do
    stage(%{reach: fn _host -> {:error, :timeout} end})
    assert check(routed(), answered: false) == {:ok, ["app.example.com"]}

    stage(%{backends: fn _protocol, _name -> {:ok, ["10.8.4.3"]} end})
    assert {:error, _message} = check(routed(), answered: false)
  end

  test "nothing is asked about a container that was not up before" do
    stage(%{
      backends: fn _protocol, _name -> {:error, :no_route} end,
      reach: fn _host -> {:error, :timeout} end
    })

    assert check(routed(), up: [], answered: false) == {:ok, []}
  end

  test "a route network Docker gives no subnet for" do
    stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, {:not_found, %{}}} end)
    assert {:error, message} = check(routed())
    assert message =~ "homelab_route_"
  end

  describe "a TCP route" do
    defp database(route) do
      routed(
        app_template: insert(:app_template, exposure_mode: :service),
        domain: nil,
        tcp_routes: [Map.merge(%{"host" => "db.example.com", "port" => 5432}, route)]
      )
    end

    test "works when the connection stays open" do
      assert check(database(%{})) == {:ok, ["db.example.com"]}
    end

    test "does not when Traefik drops it" do
      stage(%{hold_open: fn _host -> {:error, {:connection_dropped, :closed}} end})
      assert {:error, message} = check(database(%{}))
      assert message =~ "db.example.com"
    end

    test "that only takes some addresses is judged by where Traefik sends it" do
      refuse = %{hold_open: fn _host -> {:error, {:connection_dropped, :closed}} end}
      restricted = database(%{"source_range" => "192.0.2.0/24"})

      stage(refuse)
      assert check(restricted) == {:ok, ["db.example.com"]}

      stage(Map.put(refuse, :backends, fn _protocol, _name -> {:ok, ["10.8.0.2"]} end))
      assert {:error, _message} = check(restricted)
    end
  end

  test "a VPN container answers for the apps behind it, except one the operator stopped" do
    donor = routed(domain: nil, external_id: "vpn")

    for {host, attrs} <- [
          {"one.example.com", []},
          {"two.example.com", [status: :stopped, stop_reason: :operator]}
        ],
        do: routed([domain: host, network_parent_id: donor.id, tenant: donor.tenant] ++ attrs)

    assert check(donor) == {:ok, ["one.example.com"]}
  end
end
