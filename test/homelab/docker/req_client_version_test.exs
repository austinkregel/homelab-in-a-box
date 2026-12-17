defmodule Homelab.Docker.ReqClientVersionTest do
  @moduledoc """
  What the Docker client does when it can't learn the daemon's API version.

  Every request names the version it speaks, so a request can't be sent until GET
  /version answers. A failed lookup is the request's failure, with its reason, and is
  asked again next time; it never turns into a guessed version that every later
  request then uses.
  """

  # async: false because it sets the client's base_url in app env and clears the
  # persistent_term version cache.
  use ExUnit.Case, async: false

  alias Homelab.Docker.ReqClient

  setup do
    bypass = Bypass.open()
    Application.put_env(:homelab, ReqClient, base_url: "http://localhost:#{bypass.port}")
    ReqClient.reset_api_version_cache()

    on_exit(fn ->
      Application.delete_env(:homelab, ReqClient)
      ReqClient.reset_api_version_cache()
    end)

    {:ok, bypass: bypass}
  end

  defp json(conn, status, data) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(data))
  end

  test "a /version error fails the request with the reason instead of guessing", %{
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "GET", "/version", fn conn ->
      Plug.Conn.resp(conn, 500, "boom")
    end)

    assert {:error, {:api_version_unavailable, message}} = ReqClient.get("/containers/json")
    assert message =~ "HTTP 500"
  end

  test "a proxy refusing /version is named in the error", %{bypass: bypass} do
    Bypass.expect_once(bypass, "GET", "/version", fn conn ->
      Plug.Conn.resp(conn, 403, "Forbidden")
    end)

    assert {:error, {:api_version_unavailable, message}} = ReqClient.get("/containers/json")
    assert message =~ "HTTP 403"
    assert message =~ "socket proxy"
  end

  test "a /version answer without a version is refused", %{bypass: bypass} do
    Bypass.expect_once(bypass, "GET", "/version", fn conn ->
      json(conn, 200, %{"Version" => "27.0.0"})
    end)

    assert {:error, {:api_version_unavailable, _message}} = ReqClient.get("/containers/json")
  end

  test "an unreachable daemon is a connection error", %{bypass: bypass} do
    Bypass.down(bypass)

    assert {:error, {:connection_error, _reason}} = ReqClient.get("/containers/json")
  end

  test "a failed lookup is asked again, and the daemon's real version is used", %{
    bypass: bypass
  } do
    answers = :counters.new(1, [])

    Bypass.expect(bypass, "GET", "/version", fn conn ->
      :counters.add(answers, 1, 1)

      case :counters.get(answers, 1) do
        1 -> Plug.Conn.resp(conn, 503, "starting")
        _ -> json(conn, 200, %{"ApiVersion" => "1.48"})
      end
    end)

    Bypass.expect_once(bypass, "GET", "/v1.48/containers/json", fn conn ->
      json(conn, 200, [])
    end)

    assert {:error, {:api_version_unavailable, _message}} = ReqClient.get("/containers/json")
    assert {:ok, []} = ReqClient.get("/containers/json")
  end

  test "streams and pushes fail the same way, without sending anything", %{bypass: bypass} do
    Bypass.expect(bypass, "GET", "/version", fn conn ->
      Plug.Conn.resp(conn, 500, "boom")
    end)

    assert {:error, {:api_version_unavailable, _}} =
             ReqClient.post_stream("/images/create?fromImage=nginx")

    assert {:error, {:api_version_unavailable, _}} = ReqClient.push("library/nginx")

    assert {:error, {:api_version_unavailable, _}} =
             ReqClient.build("t=app", "tarbytes", fn _ -> :ok end)

    assert {:error, {:api_version_unavailable, _}} = ReqClient.stream_events(%{})
  end
end
