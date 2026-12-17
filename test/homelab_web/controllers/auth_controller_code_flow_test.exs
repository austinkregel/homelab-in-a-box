defmodule HomelabWeb.AuthControllerCodeFlowTest do
  # Sign-in is the authorization code flow. An issuer whose discovery document rules
  # that flow out is not sent the user: the provider would answer the callback with an
  # error and no code, and the callback's redirect to "/" starts the login over.
  use HomelabWeb.ConnCase, async: false

  setup do
    bypass = Bypass.open()
    issuer = "http://localhost:#{bypass.port}"

    Homelab.Settings.set("oidc_issuer", issuer)
    Homelab.Settings.set("oidc_client_id", "test-client")

    {:ok, bypass: bypass, issuer: issuer}
  end

  test "an issuer without the code response type is not sent the user", %{
    conn: conn,
    bypass: bypass,
    issuer: issuer
  } do
    serve_discovery(bypass, issuer, %{"response_types_supported" => ["id_token"]})

    conn = get(conn, "/auth/oidc")

    assert conn.status == 503
    assert conn.resp_body =~ "response_types_supported"
    assert conn.resp_body =~ "break-glass is not configured"
  end

  test "with break-glass armed, it goes there and says why", %{
    conn: conn,
    bypass: bypass,
    issuer: issuer
  } do
    enable_breakglass()
    serve_discovery(bypass, issuer, %{"grant_types_supported" => ["client_credentials"]})

    conn = get(conn, "/auth/oidc")

    assert redirected_to(conn) == "/auth/break-glass"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "grant_types_supported"
  end

  test "an issuer that supports the code flow is sent the user", %{
    conn: conn,
    bypass: bypass,
    issuer: issuer
  } do
    serve_discovery(bypass, issuer, %{"response_types_supported" => ["code", "id_token"]})

    conn = get(conn, "/auth/oidc")

    assert redirected_to(conn, 302) =~ "#{issuer}/authorize?"
  end

  defp serve_discovery(bypass, issuer, fields) do
    Bypass.stub(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(
          Map.merge(
            %{
              "issuer" => issuer,
              "authorization_endpoint" => "#{issuer}/authorize",
              "token_endpoint" => "#{issuer}/token",
              "userinfo_endpoint" => "#{issuer}/userinfo"
            },
            fields
          )
        )
      )
    end)
  end

  defp enable_breakglass do
    path = Path.join(System.tmp_dir!(), "bg-token-#{System.unique_integer([:positive])}")
    File.write!(path, String.duplicate("b", 32))
    Application.put_env(:homelab, :breakglass, token_file: path)

    on_exit(fn ->
      Application.delete_env(:homelab, :breakglass)
      File.rm(path)
    end)
  end
end
