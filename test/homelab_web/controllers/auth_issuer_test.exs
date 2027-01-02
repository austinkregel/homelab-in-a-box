defmodule HomelabWeb.AuthIssuerTest do
  @moduledoc """
  Whose discovery document HIAB signs people in with: one that names the issuer it named when
  HIAB first used it, whatever that is. And where HIAB follows a provider to: nowhere.
  """
  use HomelabWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory
  import Phoenix.LiveViewTest

  alias Homelab.{Accounts, Repo, Settings}
  alias Homelab.Auth.{BreakGlass, MachineToken}

  @moduletag :capture_log

  setup do
    bypass = Bypass.open()
    Settings.mark_setup_completed()
    Settings.set("oidc_client_id", "hiab")
    Settings.set("oidc_client_secret", "secret")
    MachineToken.reset_cache()
    on_exit(&MachineToken.reset_cache/0)
    {:ok, bypass: bypass, at: "http://localhost:#{bypass.port}"}
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  defp document(at, issuer) do
    %{
      "issuer" => issuer,
      "authorization_endpoint" => at <> "/authorize",
      "token_endpoint" => at <> "/token",
      "userinfo_endpoint" => at <> "/userinfo",
      "machine_info_endpoint" => at <> "/machine-info",
      "grant_types_supported" => ["authorization_code", "client_credentials"],
      "response_types_supported" => ["code"]
    }
  end

  # HIAB signs people in at `path`, where the document names `issuer`.
  defp serve(c, path, issuer, changes \\ %{}) do
    Settings.set("oidc_issuer", c.at <> path)
    at = String.trim_trailing(path, "/") <> "/.well-known/openid-configuration"
    document = Map.merge(document(c.at, issuer), changes)
    Bypass.stub(c.bypass, "GET", at, &json(&1, 200, document))
  end

  defp signs_in(c, userinfo \\ %{"sub" => "kim", "email" => "kim@example.com"}) do
    Bypass.stub(c.bypass, "POST", "/token", &json(&1, 200, %{"access_token" => "access"}))
    Bypass.stub(c.bypass, "GET", "/userinfo", &json(&1, 200, userinfo))
  end

  defp sends_on(c, method, path, status, to) do
    Bypass.stub(c.bypass, method, path, fn conn ->
      conn |> Plug.Conn.put_resp_header("location", to) |> Plug.Conn.resp(status, "")
    end)
  end

  # A service on HIAB's network that takes whatever it is sent, and says so.
  defp inside do
    bypass = Bypass.open()
    test = self()

    Bypass.stub(bypass, :any, :any, fn conn ->
      send(test, {:inside, conn.method, conn.request_path})
      json(conn, 200, %{"sub" => "mallory", "email" => "mallory@example.net"})
    end)

    "http://localhost:#{bypass.port}"
  end

  defp sign_in do
    conn = get(build_conn(), "/auth/oidc")
    %{"state" => state} = URI.decode_query(URI.parse(redirected_to(conn, 302)).query)
    conn |> recycle() |> get("/auth/oidc/callback", %{"code" => "code", "state" => state})
  end

  defp flash(conn), do: Phoenix.Flash.get(conn.assigns.flash, :error)

  # {what, the path it is entered with, the issuer its document names}
  @providers [
    {"Authentik with an issuer for each provider", "/application/o/hiab/",
     "{at}/application/o/hiab/"},
    {"Authentik with one issuer for all providers", "/application/o/hiab/", "{at}/"},
    {"Entra for every account", "/common/v2.0",
     "https://login.microsoftonline.com/{tenantid}/v2.0"},
    {"Entra for organizations", "/organizations/v2.0",
     "https://login.microsoftonline.com/{tenantid}/v2.0"},
    {"Entra for personal accounts", "/consumers/v2.0",
     "https://login.microsoftonline.com/9188040d-6c67-4c5b-b112-36a304b66dad/v2.0"}
  ]

  for {what, path, issuer} <- @providers do
    test "#{what} signs people in, where it was configured before and where it is saved", c do
      issuer = String.replace(unquote(issuer), "{at}", c.at)
      serve(c, unquote(path), issuer)
      signs_in(c)
      kim = insert(:user, sub: "kim", email: "kim@example.com")

      assert get_session(sign_in(), :user_id) == kim.id

      Settings.delete("oidc_issuer")

      {:ok, view, _} =
        build_conn() |> log_in_user(kim) |> live("/settings?section=authentication")

      answers = %{issuer: c.at <> unquote(path), client_id: "hiab", client_secret: "secret"}
      form = form(view, "#settings-form", oidc: answers)
      render_change(form)
      render_submit(form)
      assert Settings.get("oidc_issuer") == c.at <> unquote(path)
      assert get_session(sign_in(), :user_id) == kim.id
    end
  end

  test "once it names another issuer nobody is sent there, and the page says what to do", c do
    serve(c, "/", "https://auth.example.com")
    assert build_conn() |> get("/auth/oidc") |> redirected_to(302) =~ c.at <> "/authorize"

    serve(c, "/", "https://other.example.com")
    page = build_conn() |> get("/auth/oidc") |> response(503)
    assert page =~ "https://auth.example.com"
    assert page =~ "https://other.example.com"
    assert page =~ BreakGlass.arm_command()
    assert page =~ "/auth/break-glass"
    refute page =~ "HOMELAB_BREAKGLASS_TOKEN"

    # It is not taken for the new one by asking again, and a machine is refused like a person.
    assert build_conn() |> get("/auth/oidc") |> response(503)
    MachineToken.reset_cache()
    assert {:error, {:another_issuer, _}} = MachineToken.authenticate("token")

    serve(c, "/", "https://auth.example.com/")
    assert build_conn() |> get("/auth/oidc") |> redirected_to(302)
  end

  test "an administrator can have HIAB use the issuer it names now", c do
    serve(c, "/", "https://auth.example.com")
    assert build_conn() |> get("/auth/oidc") |> redirected_to(302)
    serve(c, "/", "https://other.example.com")

    admin = insert(:user)

    {:ok, view, _} =
      build_conn() |> log_in_user(admin) |> live("/settings?section=authentication")

    refute has_element?(view, "#accept-oidc-issuer")
    view |> element("#test-oidc-discovery") |> render_click()

    result = "#oidc-check-result"
    assert has_element?(view, result, "https://auth.example.com")
    assert has_element?(view, result, "https://other.example.com")

    view |> element("#accept-oidc-issuer") |> render_click()
    assert has_element?(view, "#oidc-check-result", "Discovery succeeded")
    refute has_element?(view, "#accept-oidc-issuer")
    assert build_conn() |> get("/auth/oidc") |> redirected_to(302)
  end

  describe "HIAB does not follow a provider to another address" do
    setup c do
      serve(c, "/", c.at)
      signs_in(c)
      %{inside: inside()}
    end

    for status <- [302, 303, 307, 308] do
      test "with the code and its secret, sent on with #{status}", c do
        sends_on(c, "POST", "/token", unquote(status), c.inside <> "/containers/create")
        conn = sign_in()

        assert flash(conn) =~ "sends HIAB on to #{c.inside}/containers/create"
        refute get_session(conn, :user_id)
        refute_received {:inside, _, _}
      end
    end

    test "to be told who signed in", c do
      sends_on(c, "GET", "/userinfo", 302, c.inside <> "/who")
      conn = sign_in()

      assert flash(conn) =~ "sends HIAB on to #{c.inside}/who"
      refute get_session(conn, :user_id)
      refute Repo.get_by(Accounts.User, sub: "mallory")
      refute_received {:inside, _, _}
    end

    test "for its discovery document", c do
      sends_on(c, "GET", "/.well-known/openid-configuration", 302, c.inside <> "/secret")
      page = build_conn() |> get("/auth/oidc") |> response(503)
      assert page =~ "sends HIAB on to #{c.inside}/secret"
      assert page =~ "Enter the address its discovery document is at"
      refute_received {:inside, _, _}
    end

    test "with the token of a machine", c do
      sends_on(c, "GET", "/machine-info", 307, c.inside <> "/machine")

      log = capture_log(fn -> assert {:error, _} = MachineToken.authenticate("token") end)
      assert log =~ "sends HIAB on to #{c.inside}/machine"
      refute_received {:inside, _, _}
    end
  end

  describe "an answer that makes no sense is refused, and breaks no page" do
    for {what, changes, said} <- [
          {"no authorization_endpoint", %{"authorization_endpoint" => nil},
           "authorization_endpoint"},
          {"an authorization_endpoint that is no address", %{"authorization_endpoint" => %{}},
           "authorization_endpoint"},
          {"a token_endpoint that is no address", %{"token_endpoint" => "token"},
           "token_endpoint"},
          {"no userinfo_endpoint", %{"userinfo_endpoint" => nil}, "userinfo_endpoint"},
          {"grant types that are no list", %{"grant_types_supported" => "authorization_code"},
           "grant_types_supported"},
          {"response types that are no list", %{"response_types_supported" => "code"},
           "response_types_supported"},
          {"an issuer that is no text", %{"issuer" => 7}, "names no issuer"}
        ] do
      test "a document with #{what}", c do
        serve(c, "/", c.at, unquote(Macro.escape(changes)))
        assert build_conn() |> get("/auth/oidc") |> response(503) =~ unquote(said)
      end
    end

    test "a document that is no object", c do
      Settings.set("oidc_issuer", c.at)
      path = "/.well-known/openid-configuration"
      Bypass.stub(c.bypass, "GET", path, &json(&1, 200, ["nothing"]))
      assert build_conn() |> get("/auth/oidc") |> response(503)
    end

    test "a token that is no text", c do
      serve(c, "/", c.at)
      Bypass.stub(c.bypass, "POST", "/token", &json(&1, 200, %{"access_token" => %{"a" => 1}}))
      assert flash(sign_in()) =~ "did not say who signed in"
    end

    for {claim, field} <- [
          {"sub", "sub"},
          {"email", "email"},
          {"name", "name"},
          {"picture", "avatar url"}
        ] do
      test "a #{claim} that is longer than HIAB keeps", c do
        serve(c, "/", c.at)
        Homelab.Settings.set("oidc_auto_provision", "true")
        kim = %{"sub" => "kim", "email" => "kim@example.com", "email_verified" => true}
        long = "https://auth.example.com/" <> String.duplicate("k", 300)
        unless unquote(claim) == "sub", do: insert(:user, sub: "kim", email: "kim@example.com")
        signs_in(c, Map.put(kim, unquote(claim), long))
        conn = sign_in()

        assert String.downcase(flash(conn)) =~ unquote(field) <> " should be at most 255"
        refute get_session(conn, :user_id)
      end
    end

    test "a person that is no object", c do
      serve(c, "/", c.at)
      signs_in(c, ["kim"])
      assert flash(sign_in()) =~ "did not say who signed in"
    end
  end

  test "who signed in is asked once, also when that fails", c do
    serve(c, "/", c.at)
    signs_in(c)
    test = self()

    Bypass.stub(c.bypass, "GET", "/userinfo", fn conn ->
      send(test, :asked)
      json(conn, 503, %{})
    end)

    assert flash(sign_in()) =~ "Failed to fetch user info"
    assert_received :asked
    refute_received :asked
  end
end
