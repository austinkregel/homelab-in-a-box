defmodule Homelab.Gateways.TraefikTest do
  use ExUnit.Case, async: false

  alias Homelab.Gateways.Traefik

  setup do
    bypass = Bypass.open()

    Application.put_env(:homelab, Homelab.Gateways.Traefik,
      api_url: "http://localhost:#{bypass.port}"
    )

    on_exit(fn -> Application.delete_env(:homelab, Homelab.Gateways.Traefik) end)

    {:ok, bypass: bypass}
  end

  describe "provision_tls/1" do
    test "queries Traefik API for TLS status", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/http/routers/app-example-com", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            "tls" => %{
              "certResolver" => "letsencrypt"
            }
          })
        )
      end)

      assert {:ok, tls_info} = Traefik.provision_tls("app.example.com")
      assert tls_info.domain == "app.example.com"
      assert tls_info.cert_resolver == "letsencrypt"
      assert tls_info.status == :active
    end

    test "returns error for nonexistent route", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/http/routers/missing-example-com", fn conn ->
        conn
        |> Plug.Conn.resp(404, "")
      end)

      assert {:error, :route_not_found} = Traefik.provision_tls("missing.example.com")
    end
  end

  describe "check_tls_expiry/1" do
    test "returns estimated expiry when not available from API", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/http/routers/app-example-com", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{"tls" => %{}}))
      end)

      assert {:ok, %DateTime{} = expiry} = Traefik.check_tls_expiry("app.example.com")
      # Should be approximately 90 days from now
      diff = DateTime.diff(expiry, DateTime.utc_now(), :day)
      assert diff >= 89 and diff <= 91
    end

    test "parses expiry date from API response", %{bypass: bypass} do
      future = DateTime.add(DateTime.utc_now(), 60 * 24 * 3600, :second)
      future_str = DateTime.to_iso8601(future)

      Bypass.expect_once(bypass, "GET", "/api/http/routers/app-example-com", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            "tls" => %{"notAfter" => future_str}
          })
        )
      end)

      assert {:ok, %DateTime{}} = Traefik.check_tls_expiry("app.example.com")
    end
  end
end
