defmodule Homelab.Docker.ReqClientStreamErrorTest do
  @moduledoc """
  `post_stream/2` fails on an error the daemon reports inside a 200 stream, whether or
  not the caller passes `:on_event`.

  Docker answers `/images/create` with 200 as soon as the pull starts, so a pull that
  fails after that (a layer that fails verification, a registry that drops the
  connection, a full disk) is reported only as a `{"error": …}` line in the stream.
  """

  # async: false: it sets the client's base URL in the app env and seeds the version cache.
  use ExUnit.Case, async: false

  alias Homelab.Docker.ReqClient

  @verification_failed "filesystem layer verification failed for digest sha256:4bf2067f77352dbd4020de43d4f41bfb3abdf8b7db0f2e5789e910459f3bcc13"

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

  # Sends each of `chunks` as one HTTP chunk, as written.
  defp stream(bypass, chunks) do
    Bypass.expect(bypass, "POST", "/v1.47/images/create", fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce(chunks, conn, fn chunk, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, chunk)
        conn
      end)
    end)
  end

  defp error_line(message),
    do: Jason.encode!(%{"errorDetail" => %{"message" => message}, "error" => message}) <> "\n"

  test "an error event after progress fails a pull made without on_event", %{bypass: bypass} do
    stream(bypass, [
      ~s|{"status":"Pulling from probe","id":"1"}\n|,
      ~s|{"status":"Pulling fs layer","progressDetail":{},"id":"4bf2067f7735"}\n|,
      error_line(@verification_failed)
    ])

    assert {:error, {:pull_failed, @verification_failed}} =
             ReqClient.post_stream("/images/create?fromImage=localhost:5000/probe&tag=1")
  end

  test "an error event split across chunks fails the pull", %{bypass: bypass} do
    line = error_line("unexpected EOF")
    {first, second} = String.split_at(line, 20)

    stream(bypass, [~s|{"status":"Pulling from probe","id":"1"}\n|, first, second])

    assert {:error, {:pull_failed, "unexpected EOF"}} =
             ReqClient.post_stream("/images/create?fromImage=localhost:5000/probe&tag=1")
  end

  test "an error event on an unterminated last line fails the pull", %{bypass: bypass} do
    stream(bypass, [
      ~s|{"status":"Pulling from probe","id":"1"}\n|,
      String.trim_trailing(error_line("write /var/lib/docker/tmp: no space left on device"))
    ])

    assert {:error, {:pull_failed, "write /var/lib/docker/tmp: no space left on device"}} =
             ReqClient.post_stream("/images/create?fromImage=localhost:5000/probe&tag=1")
  end

  # What Docker answers when it can't reach the registry, or there is no such image.
  for {status, error} <- [{500, {:http_error, 500}}, {404, {:not_found}}],
      {call, path} <- [pull: "/v1.47/images/create", push: "/v1.47/images/probe/push"],
      {call, status} != {:push, 404} do
    test "a #{call} refused with #{status} has the daemon's reason", %{bypass: bypass} do
      body = %{"message" => "Get \"https://registry.example.com/v2/\": no such host"}

      Bypass.expect(bypass, "POST", unquote(path), fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(unquote(status), Jason.encode!(body))
      end)

      send(self(), :for_the_caller)

      assert {:error, reason} =
               if(unquote(call) == :pull,
                 do: ReqClient.post_stream("/images/create?fromImage=probe&tag=1"),
                 else: ReqClient.push("probe:1")
               )

      assert reason ==
               Tuple.insert_at(
                 unquote(Macro.escape(error)),
                 tuple_size(unquote(Macro.escape(error))),
                 body
               )

      assert_received :for_the_caller
    end
  end

  test "a refusal that is not JSON is given as it is", %{bypass: bypass} do
    Bypass.expect(bypass, "POST", "/v1.47/images/create", &Plug.Conn.resp(&1, 502, "Bad gateway"))

    assert {:error, {:http_error, 502, "Bad gateway"}} =
             ReqClient.post_stream("/images/create?fromImage=probe&tag=1")
  end

  test "a stream with no error event is :ok without on_event", %{bypass: bypass} do
    stream(bypass, [
      ~s|{"status":"Pulling from library/alpine","id":"3"}\n|,
      ~s|{"status":"Status: Image is up to date for alpine:3"}\n|
    ])

    assert :ok = ReqClient.post_stream("/images/create?fromImage=alpine&tag=3")
  end

  test "a message for the caller that arrives during the pull is still delivered after it",
       %{bypass: bypass} do
    stream(bypass, [~s|{"status":"Status: Image is up to date for alpine:3"}\n|])
    send(self(), :for_the_caller)

    assert :ok = ReqClient.post_stream("/images/create?fromImage=alpine&tag=3")
    assert_received :for_the_caller
  end
end
