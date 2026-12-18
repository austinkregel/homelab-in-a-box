defmodule Homelab.Docker.ContainerReplaceRecoveryDaemonTest do
  @moduledoc """
  A replace interrupted part way, recovered against a real daemon (`:integration`): the
  daemon at `HOMELAB_TEST_DOCKER_URL`, a throwaway `docker:27-dind` whose port is
  published on 127.0.0.1. Never point it at a daemon that runs anything else: the tests
  create and remove `hiab-replace-recovery` containers on it.

  The daemon starts a container again after it restarts itself only by the container's
  restart policy, so the policy the daemon reports is what these tests assert.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 300_000

  alias Homelab.Docker.{Client, ContainerReplace, ReqClient}

  @image "alpine:3"
  @name "hiab-replace-recovery"
  @owner {"homelab.deployment_id", "replace-recovery"}
  @always %{"Name" => "always", "MaximumRetryCount" => 0}

  setup do
    url =
      System.get_env("HOMELAB_TEST_DOCKER_URL") ||
        raise "the :integration tests need HOMELAB_TEST_DOCKER_URL, the TCP URL of a " <>
                "throwaway daemon"

    Application.put_env(:homelab, ReqClient, base_url: url)
    Process.put(:docker_client, ReqClient)
    Application.put_env(:homelab, :await_health_interval_ms, 200)
    # The production window: a replacement without a healthcheck is up once it has run
    # 10 seconds with no restart.
    stable_ms = Application.fetch_env(:homelab, :await_health_stable_ms)
    Application.put_env(:homelab, :await_health_stable_ms, 10_000)

    on_exit(fn ->
      for name <- [@name, ContainerReplace.previous_name(@name)] do
        {:ok, %Req.Response{status: status}} =
          Req.delete("#{url}/containers/#{name}", params: [force: true], retry: false)

        assert status in [204, 404]
      end

      Application.delete_env(:homelab, ReqClient)
      Application.delete_env(:homelab, :await_health_interval_ms)

      case stable_ms do
        {:ok, ms} -> Application.put_env(:homelab, :await_health_stable_ms, ms)
        :error -> Application.delete_env(:homelab, :await_health_stable_ms)
      end

      ReqClient.reset_api_version_cache()
    end)

    assert :ok = Client.post_stream("/images/create?fromImage=#{@image}")
    :ok
  end

  test "a replace interrupted after the set-aside, then failing, leaves the previous " <>
         "container running with the restart policy it had" do
    assert {:ok, old} = create(["sleep", "3600"]).()
    assert {:ok, _} = Client.post("/containers/#{old}/start")

    # The app stops once the previous container is renamed aside, before it creates the
    # replacement.
    interrupted = fn ->
      case Client.get("/containers/#{@name}/json") do
        {:error, {:not_found, _}} -> exit(:replace_interrupted)
        {:ok, _held} -> create(["sleep", "3600"]).()
      end
    end

    assert :replace_interrupted =
             catch_exit(ContainerReplace.put(@name, @owner, interrupted, &start/1))

    assert {:ok, %{"HostConfig" => %{"RestartPolicy" => %{"Name" => "no"}}}} =
             Client.get("/containers/#{ContainerReplace.previous_name(@name)}/json")

    # The next replace: its container is running when it is first inspected and exits 2
    # seconds after it started, inside the window, so it is not proven. Its own policy
    # is `no`, so the daemon leaves it exited.
    assert {:error, {:replacement_not_proven, _new, {:exited, "exited", 1}}} =
             ContainerReplace.put(
               @name,
               @owner,
               create(["sh", "-c", "sleep 2; exit 1"], %{"Name" => "no"}),
               &start/1
             )

    assert {:ok,
            %{
              "Id" => ^old,
              "State" => %{"Running" => true},
              "HostConfig" => %{"RestartPolicy" => @always}
            }} = Client.get("/containers/#{@name}/json")
  end

  test "a replacement the daemon restarts inside the window is not proven, and the " <>
         "previous container runs again" do
    assert {:ok, old} = create(["sleep", "3600"]).()
    assert {:ok, _} = Client.post("/containers/#{old}/start")

    # It exits 2 seconds after it started, and its policy has the daemon start it again.
    assert {:error, {:replacement_not_proven, _new, {:restarted, _restarts}}} =
             ContainerReplace.put(
               @name,
               @owner,
               create(["sh", "-c", "sleep 2; exit 1"], %{"Name" => "on-failure"}),
               &start/1
             )

    assert {:ok,
            %{
              "Id" => ^old,
              "State" => %{"Running" => true},
              "HostConfig" => %{"RestartPolicy" => @always}
            }} = Client.get("/containers/#{@name}/json")
  end

  defp create(cmd, restart_policy \\ @always) do
    fn ->
      ContainerReplace.create_named(@name, %{
        "Image" => @image,
        "Cmd" => cmd,
        "Labels" => %{elem(@owner, 0) => elem(@owner, 1)},
        "HostConfig" => %{"RestartPolicy" => restart_policy}
      })
    end
  end

  defp start(id) do
    case Client.post("/containers/#{id}/start") do
      {:ok, _} -> {:ok, id}
      {:error, reason} -> {:error, reason}
    end
  end
end
