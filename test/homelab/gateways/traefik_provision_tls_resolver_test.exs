defmodule Homelab.Gateways.TraefikProvisionTlsResolverTest do
  @moduledoc """
  `provision_tls/1` reports the certificate resolver Traefik's API reports for the
  router, and no resolver when the router names none.
  """
  use ExUnit.Case, async: false

  alias Homelab.Gateways.Traefik

  setup do
    bypass = Bypass.open()
    previous = Application.fetch_env(:homelab, Traefik)
    Application.put_env(:homelab, Traefik, api_url: "http://localhost:#{bypass.port}")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:homelab, Traefik, value)
        :error -> Application.delete_env(:homelab, Traefik)
      end
    end)

    {:ok, bypass: bypass}
  end

  defp router_answers(bypass, router) do
    Bypass.expect_once(bypass, "GET", "/api/http/routers/app-example-com", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(router))
    end)
  end

  test "a TLS router that names no resolver reports none", %{bypass: bypass} do
    router_answers(bypass, %{"rule" => "Host(`app.example.com`)", "tls" => %{}})

    assert {:ok, %{domain: "app.example.com", cert_resolver: nil}} =
             Traefik.provision_tls("app.example.com")
  end

  test "a TLS router reports the resolver it names", %{bypass: bypass} do
    router_answers(bypass, %{"tls" => %{"certResolver" => "letsencrypt"}})

    assert {:ok, %{cert_resolver: "letsencrypt"}} = Traefik.provision_tls("app.example.com")
  end
end
