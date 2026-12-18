defmodule Homelab.Orchestrators.DockerEngineUndeployErrorsTest do
  @moduledoc """
  `DockerEngine.undeploy/1` reports what it could not do. It reads the container's
  networks, removes the container, then removes each of its legacy per-deployment
  `*_net` networks that nothing else is on (the primary network was one of these before
  the tenant network replaced it). Each of those steps can fail, and a failure is the
  undeploy's result, not `:ok`.

  Against the mocked Docker client; every call is recorded so the tests can say what was
  and was not removed.
  """

  use Homelab.DataCase, async: true

  import Mox

  alias Homelab.Orchestrators.DockerEngine

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  @container {:ok,
              %{
                "Id" => "svc1",
                "NetworkSettings" => %{
                  "Networks" => %{"homelab_t_app_net" => %{}, "homelab_tenant_t" => %{}}
                }
              }}
  @empty_network {:ok, %{"Name" => "homelab_t_app_net", "Containers" => %{}}}
  @daemon_error {:error, {:http_error, 500, %{"message" => "daemon error"}}}

  test "a container whose networks cannot be read is not removed, and the error is returned" do
    daemon(%{"/containers/svc1/json" => @daemon_error})

    assert {:error, {:container_networks_unreadable, "svc1", {:http_error, 500, _}}} =
             DockerEngine.undeploy("svc1")

    assert [{:get, "/containers/svc1/json"}] = calls()
  end

  test "a container inspect with no networks in it is an error, and nothing is removed" do
    daemon(%{"/containers/svc1/json" => {:ok, %{"Id" => "svc1"}}})

    assert {:error, {:container_networks_unreadable, "svc1", {:unexpected_inspect_body, _}}} =
             DockerEngine.undeploy("svc1")

    assert [{:get, "/containers/svc1/json"}] = calls()
  end

  test "a legacy network that cannot be read after the container is removed is an error" do
    daemon(%{
      "/containers/svc1/json" => @container,
      "/networks/homelab_t_app_net" => @daemon_error
    })

    assert {:error, {:networks_not_pruned, [{"homelab_t_app_net", {:http_error, 500, _}}]}} =
             DockerEngine.undeploy("svc1")

    assert {:delete, "/containers/svc1?force=true"} in calls()
  end

  test "a legacy network the daemon will not remove is an error" do
    daemon(%{
      "/containers/svc1/json" => @container,
      "/networks/homelab_t_app_net" => @empty_network,
      {:delete, "/networks/homelab_t_app_net"} => @daemon_error
    })

    assert {:error, {:networks_not_pruned, [{"homelab_t_app_net", {:http_error, 500, _}}]}} =
             DockerEngine.undeploy("svc1")

    assert {:delete, "/networks/homelab_t_app_net"} in calls()
  end

  test "a legacy network inspect with no container list is an error, and it is not removed" do
    daemon(%{
      "/containers/svc1/json" => @container,
      "/networks/homelab_t_app_net" => {:ok, %{"Name" => "homelab_t_app_net"}}
    })

    assert {:error,
            {:networks_not_pruned, [{"homelab_t_app_net", {:unexpected_network_body, _}}]}} =
             DockerEngine.undeploy("svc1")

    refute {:delete, "/networks/homelab_t_app_net"} in calls()
  end

  test "a legacy network already gone, on inspect or on removal, counts as removed" do
    for responses <- [
          %{"/networks/homelab_t_app_net" => {:error, {:not_found, %{}}}},
          %{
            "/networks/homelab_t_app_net" => @empty_network,
            {:delete, "/networks/homelab_t_app_net"} => {:error, {:not_found, %{}}}
          }
        ] do
      daemon(Map.put(responses, "/containers/svc1/json", @container))

      assert :ok = DockerEngine.undeploy("svc1")
    end
  end

  test "a container already gone has no networks to prune, and is removed" do
    daemon(%{
      "/containers/svc1/json" => {:error, {:not_found, %{}}},
      {:delete, "/containers/svc1?force=true"} => {:error, {:not_found, %{}}}
    })

    assert :ok = DockerEngine.undeploy("svc1")

    refute Enum.any?(calls(), &match?({_, "/networks/" <> _}, &1))
  end

  # Answers from `responses` (GETs by path, DELETEs by `{:delete, path}`); every other
  # call succeeds. Each call is recorded in order.
  defp daemon(responses) do
    test_pid = self()

    stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
      send(test_pid, {:call, {:get, path}})
      Map.fetch!(responses, path)
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
      send(test_pid, {:call, {:post, path}})
      {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
      send(test_pid, {:call, {:delete, path}})
      Map.get(responses, {:delete, path}, {:ok, %{}})
    end)
  end

  defp calls(acc \\ []) do
    receive do
      {:call, call} -> calls([call | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
