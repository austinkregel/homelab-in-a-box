defmodule Homelab.Docker.ReqClientPullStreamTest do
  @moduledoc """
  `post_stream/2` with `:on_event`: the pull's progress events reach the caller, and an
  error the daemon reports inside a 200 stream fails the call.
  """

  # async: false: it sets the client's base URL in the app env and seeds the version cache.
  use ExUnit.Case, async: false

  alias Homelab.Docker.ReqClient

  setup do
    bypass = Bypass.open()
    Application.put_env(:homelab, ReqClient, base_url: "http://localhost:#{bypass.port}")
    :persistent_term.put({ReqClient, :api_version}, "v1.47")

    on_exit(fn ->
      Application.delete_env(:homelab, ReqClient)
      ReqClient.reset_api_version_cache()
    end)

    {:ok, bypass: bypass}
  end

  defp stream(bypass, lines) do
    Bypass.expect(bypass, "POST", "/v1.47/images/create", fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce(lines, conn, fn line, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, line <> "\n")
        conn
      end)
    end)
  end

  test "gives each event to on_event", %{bypass: bypass} do
    stream(bypass, [
      ~s|{"status":"Pulling from library/alpine","id":"3"}|,
      ~s|{"status":"Digest: sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e"}|,
      ~s|{"status":"Status: Image is up to date for alpine:3"}|
    ])

    test = self()

    assert :ok =
             ReqClient.post_stream("/images/create?fromImage=alpine:3",
               on_event: &send(test, {:event, &1})
             )

    assert_received {:event, %{"status" => "Pulling from library/alpine"}}

    assert_received {:event,
                     %{
                       "status" =>
                         "Digest: sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e"
                     }}

    assert_received {:event, %{"status" => "Status: Image is up to date for alpine:3"}}
  end

  test "an error event in the stream fails the pull", %{bypass: bypass} do
    stream(bypass, [
      ~s|{"status":"Pulling from library/nope","id":"1"}|,
      ~s|{"errorDetail":{"message":"manifest unknown"},"error":"manifest unknown"}|
    ])

    assert {:error, {:pull_failed, "manifest unknown"}} =
             ReqClient.post_stream("/images/create?fromImage=nope:1", on_event: fn _ -> :ok end)
  end
end
