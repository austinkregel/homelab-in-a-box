defmodule Homelab.SignInProviders.HttpTest do
  use ExUnit.Case, async: false

  alias Homelab.SignInProviders.Http

  setup do
    bypass = Bypass.open()
    {:ok, bypass: bypass, url: "http://localhost:#{bypass.port}/"}
  end

  defp answer(bypass, status, body, headers \\ []) do
    Bypass.expect(bypass, fn conn ->
      headers
      |> Enum.reduce(conn, fn {name, value}, conn ->
        Plug.Conn.put_resp_header(conn, name, value)
      end)
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(status, body)
    end)
  end

  test "a success is its JSON", %{bypass: bypass, url: url} do
    answer(bypass, 200, ~s({"a": 1}))
    assert Http.request(:get, url) == {:ok, %{"a" => 1}}
  end

  test "a success without a body is nil", %{bypass: bypass, url: url} do
    Bypass.expect(bypass, &Plug.Conn.resp(&1, 204, ""))
    assert Http.request(:delete, url) == {:ok, nil}
  end

  test "a success that is a web page is not an answer", %{bypass: bypass, url: url} do
    Bypass.expect(bypass, fn conn ->
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, "<html>")
    end)

    assert Http.request(:get, url) == {:error, {:unexpected, "the answer is not JSON"}}
  end

  test "a refusal has what the provider says about it", %{bypass: bypass, url: url} do
    for {body, text} <- [
          {~s({"detail": "No."}), "No."},
          {~s({"error": "bad", "error_description": "Worse."}), "Worse."},
          {~s({"error": "bad"}), "bad"},
          {~s({"name": ["Taken.", "Short."]}), "name: Taken. Short."},
          {~s([]), ""}
        ] do
      answer(bypass, 400, body)
      assert Http.request(:get, url) == {:error, {:refused, 400, text}}
    end
  end

  test "a refusal says what the caller lets through", %{bypass: bypass, url: url} do
    for {body, text} <- [
          {~s({"error": "invalid_client", "error_description": "Inside."}), "invalid_client"},
          {~s({"error": "Inside."}), ""},
          {~s({"detail": "Inside."}), ""},
          {~s(["Inside."]), ""}
        ] do
      answer(bypass, 400, body)

      assert Http.request(:get, url, explain: &Http.oauth_error/1) ==
               {:error, {:refused, 400, text}}
    end
  end

  test "a redirect is not followed, and says where it goes", %{bypass: bypass, url: url} do
    answer(bypass, 302, "", [{"location", "https://elsewhere.example.com/"}])

    assert {:error, {:refused, 302, text}} = Http.request(:get, url)
    assert text =~ "https://elsewhere.example.com/"
  end

  test "a request that fails is sent once", %{bypass: bypass, url: url} do
    test = self()

    Bypass.expect(bypass, fn conn ->
      send(test, :asked)
      Plug.Conn.resp(conn, 503, "")
    end)

    assert {:error, {:refused, 503, ""}} = Http.request(:get, url)
    assert_received :asked
    refute_received :asked
  end

  test "a provider that is down can't be reached", %{bypass: bypass, url: url} do
    Bypass.down(bypass)
    assert {:error, {:unreachable, why}} = Http.request(:get, url)
    assert why =~ "refused"
  end

  test "a provider that is too slow did not answer in time" do
    Application.put_env(:homelab, :sign_in_provider_timeout_ms, 50)
    on_exit(fn -> Application.delete_env(:homelab, :sign_in_provider_timeout_ms) end)

    # Accepts the connection and never answers.
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)

    assert Http.request(:get, "http://127.0.0.1:#{port}/") ==
             {:error, {:unreachable, "it did not answer in time"}}
  end

  test "which problems leave it open whether the request was carried out" do
    assert Http.answer_lost?({:unreachable, "x"})
    assert Http.answer_lost?({:refused, 502, ""})
    assert Http.answer_lost?({:unexpected, "x"})
    refute Http.answer_lost?({:refused, 400, ""})
  end

  test "a problem is a sentence that names the provider and what is left there" do
    assert Http.describe({:unreachable, "timeout"}, "Authentik") ==
             "Authentik can't be reached: timeout."

    assert Http.describe({:refused, 403, ""}, "Authentik") == "Authentik answered HTTP 403."

    assert Http.describe({:refused, 400, "Taken."}, "Authentik") ==
             "Authentik answered HTTP 400: Taken."

    assert Http.describe({:not_ours, "Grafana"}, "Authentik") =~
             ~s(Authentik has "Grafana" in the place of what HIAB made there)

    assert Http.describe({:may_be_left_over, "HIAB", {:unreachable, "gone"}}, "aut.hair") =~
             ~s(look for "HIAB" there and delete it.)
  end
end
