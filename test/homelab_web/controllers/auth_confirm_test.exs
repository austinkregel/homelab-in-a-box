defmodule HomelabWeb.AuthConfirmTest do
  @moduledoc "The first sign-in at a provider, which moves HIAB's sign-in there."
  use HomelabWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory

  alias Homelab.{Accounts, Repo, Settings, SignInProvider}

  @settings "/settings?section=authentication"

  setup do
    old = Bypass.open()
    new = Bypass.open()
    serve(old)
    serve(new)

    Settings.mark_setup_completed()
    Settings.set("oidc_issuer", at(old))
    Settings.set("oidc_client_id", "old-client")
    Settings.set("oidc_client_secret", "old-secret")

    :ok =
      SignInProvider.use_provider(%{
        "kind" => "authentik",
        "access" => %{"address" => "https://auth.example.com", "token" => "t"},
        "emails_verified" => true,
        "client" => %{
          "issuer" => at(new),
          "client_id" => "homelab-hiab",
          "client_secret" => "new-secret",
          "redirect_uris" => []
        },
        "forward_auth" => %{"address" => "http://auth:9000/", "domain" => "example.com"},
        "sign_in" => "pending"
      })

    {:ok, old: old, new: new, admin: insert(:user, sub: "old", email: "kim@example.com")}
  end

  defp at(bypass), do: "http://localhost:#{bypass.port}"

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  defp serve(bypass) do
    Bypass.stub(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
      json(conn, 200, %{
        "issuer" => at(bypass),
        "authorization_endpoint" => at(bypass) <> "/authorize",
        "token_endpoint" => at(bypass) <> "/token",
        "userinfo_endpoint" => at(bypass) <> "/userinfo",
        "response_types_supported" => ["code"]
      })
    end)
  end

  # The provider signs in who `userinfo` says, for the client with `secret`.
  defp signs_in(bypass, secret, userinfo) do
    Bypass.stub(bypass, "POST", "/token", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case URI.decode_query(body) do
        %{"client_secret" => ^secret} -> json(conn, 200, %{"access_token" => "access"})
        _ -> json(conn, 401, %{"error" => "invalid_client"})
      end
    end)

    Bypass.stub(bypass, "GET", "/userinfo", &json(&1, 200, userinfo))
  end

  defp as(conn, user), do: Plug.Test.init_test_session(conn, %{user_id: user.id})

  defp flash(conn, kind), do: Phoenix.Flash.get(conn.assigns.flash, kind)

  # Goes to the provider, and comes back with a code.
  defp confirm(conn) do
    conn = get(conn, "/auth/oidc/confirm")
    %{query: query} = conn |> redirected_to(302) |> URI.parse()
    %{"state" => state} = URI.decode_query(query)
    conn |> recycle() |> get("/auth/oidc/callback", %{"code" => "code", "state" => state})
  end

  test "sends an administrator to the new provider, with HIAB's client there", context do
    conn = context.conn |> as(context.admin) |> get("/auth/oidc/confirm")
    location = redirected_to(conn, 302)

    assert String.starts_with?(location, at(context.new) <> "/authorize?")
    assert location =~ "client_id=homelab-hiab"
  end

  test "moves HIAB's sign-in once they come back", context do
    signs_in(context.new, "new-secret", %{"sub" => "new", "email" => "kim@example.com"})
    conn = context.conn |> as(context.admin) |> confirm()

    assert redirected_to(conn) == @settings
    assert flash(conn, :info) =~ "signs people in at Authentik"
    assert get_session(conn, :user_id) == context.admin.id
    assert Repo.reload!(context.admin).sub == "new"
    assert Settings.get("oidc_issuer") == at(context.new)

    # And from then on the login goes there.
    conn = get(build_conn(), "/auth/oidc")
    assert redirected_to(conn, 302) =~ "client_id=homelab-hiab"
  end

  test "until then people sign in where they did", context do
    signs_in(context.old, "old-secret", %{"sub" => "old", "email" => "kim@example.com"})

    conn = get(context.conn, "/auth/oidc")
    location = redirected_to(conn, 302)
    assert String.starts_with?(location, at(context.old))
    %{"state" => state} = location |> URI.parse() |> Map.get(:query) |> URI.decode_query()

    conn = conn |> recycle() |> get("/auth/oidc/callback", %{"code" => "c", "state" => state})
    assert get_session(conn, :user_id) == context.admin.id
    assert SignInProvider.pending()
  end

  for {what, status, body} <- [
        {"refuses the client", 401, %{"error" => "invalid_client"}},
        {"answers without a token", 200, %{}}
      ] do
    test "a provider that #{what} moves nothing", context do
      Bypass.stub(
        context.new,
        "POST",
        "/token",
        &json(&1, unquote(status), unquote(Macro.escape(body)))
      )

      capture_log(fn ->
        conn = context.conn |> as(context.admin) |> confirm()
        assert redirected_to(conn) == @settings
        assert flash(conn, :error)
      end)

      assert Settings.get("oidc_issuer") == at(context.old)
      assert Repo.reload!(context.admin).sub == "old"
      assert SignInProvider.pending()
    end
  end

  test "a provider that is down moves nothing, and the old sign-in goes on", context do
    Bypass.down(context.new)
    conn = context.conn |> as(context.admin) |> get("/auth/oidc/confirm")

    assert redirected_to(conn) == @settings
    assert flash(conn, :error) =~ "Authentik can't sign you in"
    assert build_conn() |> get("/auth/oidc") |> redirected_to(302) =~ at(context.old)
  end

  test "a member can't start it, nor finish it", context do
    member = insert(:user, role: :member)
    conn = context.conn |> as(member) |> get("/auth/oidc/confirm")
    assert redirected_to(conn) == "/"
    assert flash(conn, :error) =~ "administrator"

    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{user_id: member.id, oidc_confirm_state: "s"})
      |> get("/auth/oidc/callback", %{"code" => "c", "state" => "s"})

    assert redirected_to(conn) == @settings
    assert SignInProvider.pending()
  end

  test "nobody signed in can't start it once setup is done" do
    assert build_conn() |> get("/auth/oidc/confirm") |> redirected_to() == "/"
  end

  test "somebody else's administrator account there is refused", context do
    insert(:user, sub: "member", role: :member)
    signs_in(context.new, "new-secret", %{"sub" => "member", "email" => "x@example.com"})
    conn = context.conn |> as(context.admin) |> confirm()

    assert flash(conn, :error) =~ "is not an administrator here"
    assert Settings.get("oidc_issuer") == at(context.old)
  end

  test "an address that belongs to somebody else says so", context do
    insert(:user, email: "lee@example.com")
    signs_in(context.new, "new-secret", %{"sub" => "new", "email" => "lee@example.com"})
    conn = context.conn |> as(context.admin) |> confirm()

    assert flash(conn, :error) =~ "did not move: Email has already been taken"
  end

  test "during setup, the first person to come back is the administrator", context do
    Repo.delete!(context.admin)
    Settings.delete("setup_completed")
    for key <- ~w(oidc_issuer oidc_client_id oidc_client_secret), do: Settings.delete(key)
    signs_in(context.new, "new-secret", %{"sub" => "new", "email" => "kim@example.com"})

    conn = confirm(context.conn)
    assert redirected_to(conn) == "/setup?step=3"
    assert Accounts.admin?(Accounts.get_user(get_session(conn, :user_id)))
    assert SignInProvider.active?(SignInProvider.current())
  end

  test "break-glass gets in while it waits, and can finish it", context do
    path = Path.join(System.tmp_dir!(), "bg-token-#{System.unique_integer([:positive])}")
    token = String.duplicate("b", 32)
    File.write!(path, token)
    Application.put_env(:homelab, :breakglass, token_file: path)
    on_exit(fn -> Application.delete_env(:homelab, :breakglass) end)

    signs_in(context.new, "new-secret", %{
      "sub" => "new",
      "email" => "kim@example.com",
      "email_verified" => true
    })

    conn = post(context.conn, "/auth/break-glass", %{"token" => token})
    conn = conn |> recycle() |> confirm()

    assert get_session(conn, :user_id) == context.admin.id
    assert Settings.get("oidc_issuer") == at(context.new)
  end

  test "without a provider that waits there is nothing to confirm", context do
    signs_in(context.new, "new-secret", %{"sub" => "new", "email" => "kim@example.com"})
    conn = context.conn |> as(context.admin) |> confirm()

    conn = conn |> recycle() |> get("/auth/oidc/confirm")
    assert redirected_to(conn) == @settings
    assert flash(conn, :error) =~ "no sign-in provider that waits"
  end

  test "somebody from before the move with an unverified address is told why", context do
    insert(:user, sub: "former:9:lee", email: "lee@example.com", role: :member)
    signs_in(context.old, "old-secret", %{"sub" => "lee", "email" => "lee@example.com"})

    conn =
      context.conn
      |> Plug.Test.init_test_session(%{oidc_state: "s"})
      |> get("/auth/oidc/callback", %{"code" => "c", "state" => "s"})

    assert response(conn, 403) =~ "does not say that the address is verified"
  end
end
