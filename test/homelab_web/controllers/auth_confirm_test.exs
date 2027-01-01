defmodule HomelabWeb.AuthConfirmTest do
  @moduledoc "The first sign-in at a provider, which moves HIAB's sign-in there."
  use HomelabWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory

  alias Homelab.{Accounts, Repo, Settings, SignInProvider}
  alias Homelab.Test.FakeAuthentik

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

    :ok = SignInProvider.use_provider(provider(at(new)))
    {:ok, old: old, new: new, admin: insert(:user, sub: "old", email: "kim@example.com")}
  end

  defp provider(issuer) do
    %{
      "kind" => "authentik",
      "access" => %{"address" => "https://auth.example.com", "token" => "t"},
      "emails_verified" => true,
      "client" => %{
        "issuer" => issuer,
        "client_id" => "homelab-hiab",
        "client_secret" => "new-secret",
        "redirect_uris" => []
      },
      "forward_auth" => %{"address" => "http://auth:9000/", "domain" => "example.com"},
      "sign_in" => "pending"
    }
  end

  defp at(bypass), do: "http://localhost:#{bypass.port}"

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  defp serve(bypass, changes \\ %{}) do
    document = %{
      "issuer" => at(bypass),
      "authorization_endpoint" => at(bypass) <> "/authorize",
      "token_endpoint" => at(bypass) <> "/token",
      "userinfo_endpoint" => at(bypass) <> "/userinfo",
      "response_types_supported" => ["code"]
    }

    Bypass.stub(
      bypass,
      "GET",
      "/.well-known/openid-configuration",
      &json(&1, 200, Map.merge(document, changes))
    )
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
    conn = post(conn, "/auth/oidc/confirm")
    conn |> recycle() |> get("/auth/oidc/callback", %{"code" => "code", "state" => state(conn)})
  end

  # What the provider is asked with.
  defp asked(conn),
    do: conn |> redirected_to(302) |> URI.parse() |> Map.get(:query) |> URI.decode_query()

  defp state(conn), do: asked(conn)["state"]

  test "sends an administrator to the new provider, with HIAB's client there", context do
    conn = context.conn |> as(context.admin) |> post("/auth/oidc/confirm")

    assert String.starts_with?(redirected_to(conn, 302), at(context.new) <> "/authorize?")
    assert %{"client_id" => "homelab-hiab"} = asked(conn)
  end

  test "does not start with a link somebody was sent", context do
    conn = context.conn |> as(context.admin) |> get("/auth/oidc/confirm")
    assert conn.status == 404
    refute get_session(conn, :oidc_confirm_state)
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
    assert String.starts_with?(redirected_to(conn, 302), at(context.old))

    params = %{"code" => "c", "state" => state(conn)}
    conn = conn |> recycle() |> get("/auth/oidc/callback", params)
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
    conn = context.conn |> as(context.admin) |> post("/auth/oidc/confirm")

    assert redirected_to(conn) == @settings
    assert flash(conn, :error) =~ "Authentik can't sign you in"
    assert build_conn() |> get("/auth/oidc") |> redirected_to(302) =~ at(context.old)
  end

  for {what, changes, said} <- [
        {"is of another issuer", %{"issuer" => "https://other.example.com"},
         "is for the issuer https://other.example.com"},
        {"sends HIAB elsewhere with its secret",
         %{"token_endpoint" => "http://10.0.0.5:2375/containers/create"},
         "sends HIAB to another address"},
        {"sends HIAB elsewhere with somebody's token",
         %{"userinfo_endpoint" => "http://10.0.0.5/userinfo"}, "sends HIAB to another address"}
      ] do
    test "a provider whose discovery document #{what} is not used", context do
      serve(context.new, unquote(Macro.escape(changes)))
      conn = context.conn |> as(context.admin) |> post("/auth/oidc/confirm")

      assert redirected_to(conn) == @settings
      assert flash(conn, :error) =~ unquote(said)
    end
  end

  test "an answer is taken once, and one that failed is not tried again", context do
    signs_in(context.new, "another-secret", %{"sub" => "new", "email" => "kim@example.com"})
    conn = context.conn |> as(context.admin) |> post("/auth/oidc/confirm")
    params = %{"code" => "code", "state" => state(conn)}

    capture_log(fn ->
      conn = conn |> recycle() |> get("/auth/oidc/callback", params)
      assert flash(conn, :error) =~ "invalid_client (HTTP 401)"
      refute get_session(conn, :oidc_confirm_state)
      refute get_session(conn, :oidc_confirm_verifier)

      conn = conn |> recycle() |> get("/auth/oidc/callback", params)
      assert flash(conn, :error) =~ "Invalid state"
    end)
  end

  test "somebody who turns back at the provider can start over", context do
    conn = context.conn |> as(context.admin) |> post("/auth/oidc/confirm")
    params = %{"error" => "access_denied", "state" => state(conn)}
    conn = conn |> recycle() |> get("/auth/oidc/callback", params)

    assert redirected_to(conn) == @settings
    assert flash(conn, :error) =~ "did not sign you in"
    refute get_session(conn, :oidc_confirm_state)
  end

  test "a member can't start it, nor finish it", context do
    member = insert(:user, role: :member)
    conn = context.conn |> as(member) |> post("/auth/oidc/confirm")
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
    assert build_conn() |> post("/auth/oidc/confirm") |> redirected_to() == "/"
  end

  test "an ID that was somebody else's at the issuer before is the mover's now", context do
    lee = insert(:user, sub: "2", email: "lee@example.com")
    signs_in(context.new, "new-secret", %{"sub" => "2", "email" => "kim@example.com"})
    conn = context.conn |> as(context.admin) |> confirm()

    assert get_session(conn, :user_id) == context.admin.id
    assert Repo.reload!(context.admin).sub == "2"
    assert Repo.reload!(lee).sub == "former:#{lee.id}:2"
    assert Repo.reload!(lee).email == "lee@example.com"
  end

  test "at the issuer HIAB has, somebody else who has an account is refused", context do
    Settings.set("oidc_issuer", at(context.new))
    insert(:user, sub: "2", email: "lee@example.com")
    signs_in(context.new, "new-secret", %{"sub" => "2", "email" => "lee@example.com"})
    conn = context.conn |> as(context.admin) |> confirm()

    assert flash(conn, :error) =~ "signed in as somebody else who has an account here"
    assert get_session(conn, :user_id) == context.admin.id
    assert SignInProvider.pending()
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

    conn = conn |> recycle() |> post("/auth/oidc/confirm")
    assert redirected_to(conn) == @settings
    assert flash(conn, :error) =~ "no sign-in provider that waits"
  end

  describe "while the provider is asked who signed in" do
    # `meanwhile` happens between the question and the answer.
    setup context do
      kim = %{"sub" => "new", "email" => "kim@example.com"}
      signs_in(context.new, "new-secret", kim)

      confirm = fn meanwhile ->
        Bypass.stub(context.new, "GET", "/userinfo", fn conn ->
          meanwhile.()
          json(conn, 200, kim)
        end)

        context.conn |> as(context.admin) |> confirm()
      end

      %{confirm: confirm, kim: kim}
    end

    test "somebody else can confirm it", context do
      %{"client" => client} = SignInProvider.pending()

      conn =
        context.confirm.(fn ->
          {:ok, _} = SignInProvider.confirm(context.kim, context.admin, client)
        end)

      assert redirected_to(conn) == @settings
      assert flash(conn, :error) =~ "no longer waits for a first sign-in"
      assert Settings.get("oidc_issuer") == at(context.new)
      assert SignInProvider.active?(SignInProvider.current())
    end

    test "another provider can take its place, and is not taken for it", context do
      third = "https://third.example.com"
      conn = context.confirm.(fn -> :ok = SignInProvider.use_provider(provider(third)) end)

      assert flash(conn, :error) =~ "no longer waits for a first sign-in"
      assert Settings.get("oidc_issuer") == at(context.old)
      assert Repo.reload!(context.admin).sub == "old"
      assert %{"client" => %{"issuer" => ^third}} = SignInProvider.pending()
    end

    test "it can be unlinked", context do
      conn = context.confirm.(fn -> :ok = SignInProvider.unlink(leave: true) end)
      assert flash(conn, :error) =~ "no longer waits for a first sign-in"
      assert Settings.get("oidc_issuer") == at(context.old)
    end
  end

  test "a former person is refused, not failed, while Authentik makes no sense", context do
    insert(:user, sub: "former:9:lee", email: "lee@example.com", role: :member)
    provider = Map.put(provider(at(context.new)), "access", FakeAuthentik.access())
    :ok = SignInProvider.use_provider(provider)
    FakeAuthentik.answer(FakeAuthentik.start(), "GET", "/admin/settings/", [])

    lee = %{"sub" => "lee", "email" => "lee@example.com", "email_verified" => true}
    signs_in(context.old, "old-secret", lee)
    conn = get(build_conn(), "/auth/oidc")
    params = %{"code" => "code", "state" => state(conn)}
    assert conn |> recycle() |> get("/auth/oidc/callback", params) |> response(403)
  end

  test "a code is redeemed with the secret of the browser session it was asked in", context do
    test = self()

    Bypass.stub(context.new, "POST", "/token", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:redeemed, URI.decode_query(body)})
      json(conn, 200, %{"access_token" => "access"})
    end)

    user = %{"sub" => "new", "email" => "kim@example.com"}
    Bypass.stub(context.new, "GET", "/userinfo", &json(&1, 200, user))

    conn = context.conn |> as(context.admin) |> post("/auth/oidc/confirm")
    asked = asked(conn)
    params = %{"code" => "code", "state" => asked["state"]}
    conn = conn |> recycle() |> get("/auth/oidc/callback", params)

    assert redirected_to(conn) == @settings
    assert_received {:redeemed, %{"code_verifier" => verifier}}
    assert asked["code_challenge_method"] == "S256"

    assert Base.url_decode64!(asked["code_challenge"], padding: false) ==
             :crypto.hash(:sha256, verifier)
  end

  describe "a client whose secret was changed at the provider" do
    setup context do
      # HIAB signs people in with it, and Authentik has it under the same id.
      provider = SignInProvider.current()
      client = Map.merge(provider["client"], %{"provider" => 9, "application" => "homelab-hiab"})

      :ok =
        SignInProvider.use_provider(%{
          provider
          | "client" => client,
            "access" => FakeAuthentik.access()
        })

      for key <- ~w(issuer client_id client_secret),
          do: Settings.set("oidc_#{key}", client[key])

      fake = FakeAuthentik.start()

      object = %{
        "pk" => 9,
        "name" => "Homelab-in-a-box (homelab-hiab, 00c0ffee)",
        "client_id" => "homelab-hiab",
        "client_secret" => "rotated"
      }

      FakeAuthentik.add(fake, "providers/oauth2", object)
      signs_in(context.new, "rotated", %{"sub" => "old", "email" => "kim@example.com"})
      %{fake: fake}
    end

    defp sign_in(conn) do
      conn = get(conn, "/auth/oidc")
      conn |> recycle() |> get("/auth/oidc/callback", %{"code" => "c", "state" => state(conn)})
    end

    test "signs people in again, without anybody doing anything", context do
      capture_log(fn ->
        conn = sign_in(context.conn)
        assert redirected_to(conn) == "/auth/oidc"
        assert Settings.get("oidc_client_secret") == "rotated"

        conn = conn |> recycle() |> sign_in()
        assert get_session(conn, :user_id) == context.admin.id
      end)
    end

    test "is not asked for over and over when the provider does not say it", context do
      FakeAuthentik.fail(context.fake, "GET", "/providers/oauth2/", 403)

      capture_log(fn ->
        conn = sign_in(context.conn)
        assert redirected_to(conn) == "/"
        assert flash(conn, :error) =~ "invalid_client"
      end)
    end
  end

  test "somebody from before the move with an unverified address is told why", context do
    insert(:user, sub: "former:9:lee", email: "lee@example.com", role: :member)
    signs_in(context.old, "old-secret", %{"sub" => "lee", "email" => "lee@example.com"})
    assert refused() =~ "does not say that the address is verified"
  end

  test "somebody with two accounts from before the move is told why", context do
    for {email, n} <- [{"Lee@example.com", 8}, {"lee@example.com", 9}],
        do: insert(:user, sub: "former:#{n}:lee", email: email, role: :member)

    signs_in(context.old, "old-secret", %{"sub" => "lee", "email" => "LEE@example.com"})
    assert refused() =~ "several accounts with your email address"
  end

  test "somebody the provider calls like an account of HIAB's own is told why", context do
    {:ok, _} = Accounts.get_or_create_breakglass_admin()
    user = %{"sub" => "breakglass:breakglass", "email" => "max@example.net"}
    signs_in(context.old, "old-secret", user)
    assert refused() =~ "an ID that this instance keeps"
  end

  # What the page says to somebody who signed in and gets no account.
  defp refused do
    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{oidc_state: "s"})
      |> get("/auth/oidc/callback", %{"code" => "c", "state" => "s"})

    refute get_session(conn, :user_id)
    response(conn, 403)
  end
end
