defmodule Homelab.Docker.ReqClientSocketTest do
  @moduledoc """
  Which daemon the Docker client sends a request to.

  The host's `/var/run/docker.sock` is a real daemon running real workloads, so the test
  environment configures no socket. A test reaches a daemon only through the base URL it
  sets, and a request made with neither raises rather than going anywhere.
  """

  # async: false because it reads and sets the client's app env and the persistent_term
  # API-version cache, which other Docker client tests set too.
  use ExUnit.Case, async: false

  alias Homelab.Docker.ReqClient

  setup do
    ReqClient.reset_api_version_cache()
    on_exit(&ReqClient.reset_api_version_cache/0)
  end

  test "the test environment configures no Docker socket" do
    assert Application.get_env(:homelab, :docker_socket) == nil
    assert ReqClient.socket_path() == nil
  end

  describe "with neither a base URL nor a socket configured" do
    # Each precondition is asserted before any request is made: were a socket configured,
    # the request below would go to it.
    setup do
      assert ReqClient.socket_path() == nil
      assert Application.get_env(:homelab, ReqClient) == nil
      :ok
    end

    test "the API-version lookup raises, naming both settings" do
      error = assert_raise RuntimeError, fn -> ReqClient.get("/containers/json") end

      assert error.message =~ "config :homelab, Homelab.Docker.ReqClient, base_url:"
      assert error.message =~ "config :homelab, :docker_socket"
    end

    test "every request raises once the API version is known" do
      :persistent_term.put({ReqClient, :api_version}, "v1.47")

      requests = [
        fn -> ReqClient.get("/containers/json") end,
        fn -> ReqClient.post("/containers/x/start") end,
        fn -> ReqClient.delete("/containers/x") end,
        fn -> ReqClient.post_stream("/images/create?fromImage=nginx&tag=latest") end,
        fn -> ReqClient.build("t=app", "tarbytes", fn _ -> :ok end) end,
        fn -> ReqClient.push("library/nginx") end,
        fn -> ReqClient.stream_events(%{}) end,
        fn -> ReqClient.upload_archive("x", "/tmp", "tarbytes") end
      ]

      for request <- requests do
        error = assert_raise RuntimeError, request
        assert error.message =~ "config :homelab, :docker_socket"
      end
    end
  end

  describe "with a socket configured" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "homelab-docker-sock-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      path = Path.join(dir, "docker.sock")

      start_supervised!(
        {Bandit,
         plug: {Homelab.Test.FunPlug, &fake_daemon/1},
         scheme: :http,
         ip: {:local, path},
         port: 0,
         startup_log: false}
      )

      previous = Application.fetch_env(:homelab, :docker_socket)
      Application.put_env(:homelab, :docker_socket, path)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:homelab, :docker_socket, value)
          :error -> Application.delete_env(:homelab, :docker_socket)
        end

        File.rm_rf!(dir)
      end)

      {:ok, path: path}
    end

    test "requests go over that socket", %{path: path} do
      assert ReqClient.socket_path() == path
      assert {:ok, [%{"Id" => "over-the-socket"}]} = ReqClient.get("/containers/json")
    end
  end

  # Answers the version lookup and one listing, as a daemon on the socket would.
  defp fake_daemon(%Plug.Conn{request_path: "/version"} = conn),
    do: json(conn, %{"ApiVersion" => "1.47"})

  defp fake_daemon(%Plug.Conn{request_path: "/v1.47/containers/json"} = conn),
    do: json(conn, [%{"Id" => "over-the-socket"}])

  defp json(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(body))
  end
end
