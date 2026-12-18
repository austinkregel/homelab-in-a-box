defmodule Homelab.Orchestrators.DockerEnginePullStreamErrorTest do
  @moduledoc """
  `DockerEngine.pull/1` through the real `ReqClient`, against a daemon that answers the
  pull with 200 and then reports the failure in the stream.

  The daemon still holds the previous image under the tag. A pull that failed must fail
  the release step, not identify that previous image as the one it pulled.
  """

  use Homelab.DataCase, async: false

  alias Homelab.Docker.ReqClient
  alias Homelab.Orchestrators.DockerEngine

  @image "registry.example.test/team/app:2"
  @previous_id "sha256:846446f1570e732233d3026bfa80b922f2b2dee4a2bc9f0bf57825171ef9bd49"
  @failure "filesystem layer verification failed for digest sha256:4bf2067f77352dbd4020de43d4f41bfb3abdf8b7db0f2e5789e910459f3bcc13"

  setup do
    bypass = Bypass.open()
    Application.put_env(:homelab, ReqClient, base_url: "http://localhost:#{bypass.port}")
    :persistent_term.put({ReqClient, :api_version}, "v1.47")
    Process.put(:docker_client, ReqClient)

    on_exit(fn ->
      Application.delete_env(:homelab, ReqClient)
      ReqClient.reset_api_version_cache()
    end)

    test = self()

    Bypass.stub(bypass, :any, :any, fn
      %{method: "POST", request_path: "/v1.47/images/create"} = conn ->
        send(test, :pulled)
        conn = Plug.Conn.send_chunked(conn, 200)
        {:ok, conn} = Plug.Conn.chunk(conn, ~s|{"status":"Pulling from team/app","id":"2"}\n|)

        {:ok, conn} =
          Plug.Conn.chunk(
            conn,
            Jason.encode!(%{"errorDetail" => %{"message" => @failure}, "error" => @failure}) <>
              "\n"
          )

        conn

      %{method: "GET"} = conn ->
        send(test, :inspected)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{"Id" => @previous_id}))
    end)

    :ok
  end

  test "a pull the daemon fails inside the stream fails, and names no image" do
    spec = %{image: @image, image_source: :registry}

    assert {:error, {:pull_failed, @image, {:pull_failed, @failure}}} = DockerEngine.pull(spec)
    assert_received :pulled
    refute_received :inspected
  end
end
