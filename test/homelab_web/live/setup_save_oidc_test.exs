defmodule HomelabWeb.SetupSaveOidcTest do
  @moduledoc """
  Setup's authentication step saves an issuer only after discovering it and checking it can do the
  authorization code flow, as Settings › Authentication does. Saving one turns sign-in on
  once setup completes, so an issuer that can't work would lock everyone out; it is
  refused with the reason on the field instead.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Settings

  setup :set_mox_global

  setup do
    Settings.set("setup_completed", "false")

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    on_exit(fn ->
      Enum.each(~w(oidc_issuer oidc_client_id oidc_client_secret), &Settings.evict/1)
    end)

    {:ok, bypass: Bypass.open()}
  end

  defp serve_discovery(bypass, fields) do
    Bypass.stub(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
      issuer = "http://localhost:#{bypass.port}"

      doc =
        Map.merge(
          %{
            "issuer" => issuer,
            "authorization_endpoint" => "#{issuer}/authorize",
            "token_endpoint" => "#{issuer}/token",
            "userinfo_endpoint" => "#{issuer}/userinfo",
            "jwks_uri" => "#{issuer}/jwks"
          },
          fields
        )

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.resp(200, Jason.encode!(doc))
    end)

    "http://localhost:#{bypass.port}"
  end

  # The client id field is on screen only after a discovery on blur succeeded, and the
  # issuer can be edited again after that, so the save is submitted with both fields.
  defp save(view, issuer) do
    view
    |> element("#oidc-form")
    |> render_submit(%{
      "oidc" => %{
        "oidc_issuer" => issuer,
        "oidc_client_id" => "hiab",
        "oidc_client_secret" => "s3cret"
      }
    })
  end

  test "an issuer that can't do the code flow is refused with the reason on the field", %{
    conn: conn,
    bypass: bypass
  } do
    issuer =
      serve_discovery(bypass, %{
        "grant_types_supported" => ["client_credentials"],
        "response_types_supported" => ["code"]
      })

    {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")
    save(view, issuer)

    assert has_element?(view, "#oidc_oidc_issuer[aria-invalid=true]")
    assert has_element?(view, "#oidc-form", "does not include authorization_code")
    assert has_element?(view, "#oidc-form")
    assert Settings.get("oidc_issuer") == nil
    assert Settings.get("oidc_client_id") == nil
    assert Settings.get("oidc_client_secret") == nil
  end

  test "an issuer that can't be reached is refused with the reason on the field", %{
    conn: conn,
    bypass: bypass
  } do
    issuer = "http://localhost:#{bypass.port}"
    Bypass.down(bypass)

    {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")
    save(view, issuer)

    assert has_element?(view, "#oidc_oidc_issuer[aria-invalid=true]")
    assert has_element?(view, "#oidc-form", "Could not reach #{issuer}")
    assert Settings.get("oidc_issuer") == nil
  end

  test "an issuer that can do the code flow is saved and setup moves on", %{
    conn: conn,
    bypass: bypass
  } do
    issuer =
      serve_discovery(bypass, %{
        "grant_types_supported" => ["authorization_code"],
        "response_types_supported" => ["code"]
      })

    {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")
    save(view, issuer)

    assert_patch(view, ~p"/setup?step=4")
    assert Settings.get("oidc_issuer") == issuer
    assert Settings.get("oidc_client_id") == "hiab"
  end
end
