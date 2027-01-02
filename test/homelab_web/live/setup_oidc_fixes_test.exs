defmodule HomelabWeb.SetupOidcFixesTest do
  @moduledoc """
  Setup's own-OIDC form: discovery fails, and says why, for an issuer that cannot do the
  authorization code flow; and the copy buttons own their contents.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  setup :set_mox_global

  setup do
    Homelab.Settings.set("setup_completed", "false")

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    :ok
  end

  defp discover(conn, doc) do
    bypass = Bypass.open()
    issuer = "http://localhost:#{bypass.port}"

    Bypass.expect_once(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.resp(200, Jason.encode!(doc.(issuer)))
    end)

    {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

    view
    |> form("#oidc-form", %{"oidc" => %{"oidc_issuer" => issuer}})
    |> render_change()

    render_click(view, "discover_oidc", %{})
    view
  end

  defp doc(fields) do
    fn issuer ->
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
    end
  end

  describe "discovery" do
    test "an issuer without the authorization_code grant fails, naming the field", %{
      conn: conn
    } do
      view =
        discover(
          conn,
          doc(%{
            "grant_types_supported" => ["client_credentials"],
            "response_types_supported" => ["code"]
          })
        )

      refute has_element?(view, "#setup-oidc-discovered")
      assert has_element?(view, "#setup-oidc-discovery-failed", "grant_types_supported")
      assert has_element?(view, "#setup-oidc-discovery-failed", "authorization_code")
    end

    test "an issuer without the code response type fails, naming the field", %{conn: conn} do
      view =
        discover(
          conn,
          doc(%{
            "grant_types_supported" => ["authorization_code"],
            "response_types_supported" => ["id_token"]
          })
        )

      refute has_element?(view, "#setup-oidc-discovered")
      assert has_element?(view, "#setup-oidc-discovery-failed", "response_types_supported")
    end

    test "an issuer that omits response_types_supported fails", %{conn: conn} do
      view = discover(conn, doc(%{"grant_types_supported" => ["authorization_code"]}))

      refute has_element?(view, "#setup-oidc-discovered")

      assert has_element?(
               view,
               "#setup-oidc-discovery-failed",
               "no response_types_supported"
             )
    end

    test "an issuer that omits grant_types_supported gets the spec's default and passes", %{
      conn: conn
    } do
      view = discover(conn, doc(%{"response_types_supported" => ["code"]}))

      assert has_element?(view, "#setup-oidc-discovered", "Authorization code")
      refute has_element?(view, "#setup-oidc-discovery-failed")
    end
  end

  test "each copy button is left to its hook between renders", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/setup?step=3&way=oidc")

    buttons =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#setup-provider-values button[data-copy-text]")

    assert Enum.count(buttons) == 2

    refute has_element?(
             view,
             "#setup-provider-values button[data-copy-text]:not([phx-update=ignore])"
           )
  end
end
