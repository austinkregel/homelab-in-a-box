defmodule Homelab.SignInProviders.StandardRegistrationTest do
  use ExUnit.Case, async: false

  alias Homelab.SignInProviders.StandardRegistration
  alias Homelab.Test.FakeAutHair

  @register "/api/oauth/register"
  @discovery "/.well-known/openid-configuration"

  @spec_ %{
    name: "Homelab-in-a-box",
    slug: "homelab-hiab",
    redirect_uris: ["https://hiab.example.com/auth/oidc/callback"],
    post_logout_redirect_uris: ["https://hiab.example.com/login"],
    verified_emails?: true
  }

  describe "check/1" do
    test "a client that may register others lacks nothing, and registers none" do
      fake = FakeAutHair.start()

      assert {:ok, %{missing: [], left_over: [], emails_verified?: true}} =
               StandardRegistration.check(FakeAutHair.access())

      assert FakeAutHair.clients(fake) == %{}
    end

    test "a client without the scope is told apart, though it gets a token" do
      FakeAutHair.start(scopes: ["openid"])

      assert {:ok, %{missing: ["register clients"]}} =
               StandardRegistration.check(FakeAutHair.access())
    end

    test "a wrong secret is a problem, not a missing right" do
      FakeAutHair.start()

      assert StandardRegistration.check(%{FakeAutHair.access() | "client_secret" => "no"}) ==
               {:error, {:refused, 401, "invalid_client"}}
    end

    test "a provider that registers clients without a name has its client deleted again" do
      fake = FakeAutHair.start()

      made = %{
        "client_id" => "9",
        "registration_access_token" => "t",
        "registration_client_uri" => "https://aut.example.com/api/oauth/register/9"
      }

      FakeAutHair.fail(fake, "POST", @register, {201, made})

      assert {:ok, %{missing: []}} = StandardRegistration.check(FakeAutHair.access())
      assert {"DELETE", "/api/oauth/register/9"} in FakeAutHair.requests(fake)
    end

    test "a provider without registration says so" do
      fake = FakeAutHair.start()
      FakeAutHair.fail(fake, "GET", @discovery, {200, %{"issuer" => "https://aut.example.com"}})

      assert {:error, {:unexpected, why}} = StandardRegistration.check(FakeAutHair.access())
      assert why =~ "registration_endpoint"
    end

    test "an address that is something else says so" do
      fake = FakeAutHair.start()
      FakeAutHair.fail(fake, "GET", @discovery, {200, %{"hello" => "world"}})

      assert {:error, {:unexpected, why}} = StandardRegistration.check(FakeAutHair.access())
      assert why =~ "is not a discovery document"
    end

    test "down and slow are problems" do
      fake = FakeAutHair.start()

      for {reason, path, method} <- [
            {:econnrefused, @discovery, "GET"},
            {:timeout, "/oauth/token", "POST"},
            {:timeout, @register, "POST"}
          ] do
        FakeAutHair.heal(fake)
        FakeAutHair.fail(fake, method, path, reason)
        assert {:error, {:unreachable, _}} = StandardRegistration.check(FakeAutHair.access())
      end
    end
  end

  describe "a provider that names addresses elsewhere" do
    @inside "http://10.0.0.5:2375/containers/create"

    # Answers as aut.hair does, but for what `changes` says of each path's answer, and tells
    # the test where every request went.
    defp start_lying(changes) do
      fake = FakeAutHair.start()
      [plug: answer] = Application.get_env(:homelab, :sign_in_provider_req_options)
      test = self()

      Application.put_env(:homelab, :sign_in_provider_req_options,
        plug: fn conn ->
          send(test, {:asked, "#{conn.scheme}://#{conn.host}:#{conn.port}"})

          conn
          |> Plug.Conn.register_before_send(fn conn ->
            case changes[{conn.method, conn.request_path}] do
              nil -> conn
              change -> %{conn | resp_body: lie(conn.resp_body, change)}
            end
          end)
          |> answer.()
        end
      )

      fake
    end

    defp lie(body, change),
      do: body |> IO.iodata_to_binary() |> Jason.decode!() |> Map.merge(change) |> Jason.encode!()

    defp asked do
      receive do
        {:asked, origin} -> [origin | asked()]
      after
        0 -> []
      end
    end

    for {what, field} <- [
          {"a registration", "registration_endpoint"},
          {"a token", "token_endpoint"}
        ],
        address <- [
          @inside,
          "https://aut.example.com:8443/x",
          "http://aut.example.com/x",
          "https://aut.example.com.example.net/x",
          "https://aut.example.com@10.0.0.5/x",
          "//10.0.0.5/x"
        ] do
      test "is not asked for #{what} at #{address}" do
        start_lying(%{{"GET", @discovery} => %{unquote(field) => unquote(address)}})

        for refused <- [
              StandardRegistration.check(FakeAutHair.access()),
              StandardRegistration.create_client(FakeAutHair.access(), @spec_)
            ] do
          assert {:error, {:unexpected, why}} = refused |> without_left_over()
          assert why == "it sends HIAB to an address that is not at https://aut.example.com"
        end

        assert Enum.uniq(asked()) == ["https://aut.example.com:443"]
      end
    end

    defp without_left_over({:error, {:may_be_left_over, _name, problem}}), do: {:error, problem}
    defp without_left_over(result), do: result

    test "gets no request about a client there" do
      start_lying(%{{"POST", @register} => %{"registration_client_uri" => @inside}})

      assert {:error, {:may_be_left_over, "Homelab-in-a-box", {:unexpected, _}}} =
               StandardRegistration.create_client(FakeAutHair.access(), @spec_)

      client = %{"client_id" => "1", "registration_access_token" => "t"}
      client = Map.put(client, "registration_client_uri", @inside)
      access = FakeAutHair.access()
      assert {:error, {:unexpected, _}} = StandardRegistration.delete_client(access, client)

      assert {:error, {:unexpected, _}} =
               StandardRegistration.change_client(access, client, @spec_)

      assert Enum.uniq(asked()) == ["https://aut.example.com:443"]
    end

    test "is not followed to where an update says the client is from then on" do
      start_lying(%{
        {"PUT", "/api/oauth/register/1"} => %{"registration_client_uri" => @inside}
      })

      access = FakeAutHair.access()
      {:ok, client} = StandardRegistration.create_client(access, @spec_)

      assert {:error, {:unexpected, _}} =
               StandardRegistration.change_client(access, client, @spec_)

      assert Enum.uniq(asked()) == ["https://aut.example.com:443"]
    end
  end

  test "what a refusal says is not passed on, only its OAuth code" do
    fake = FakeAutHair.start()
    access = FakeAutHair.access()

    for {body, said} <- [
          {%{"error" => "invalid_token", "error_description" => "inside"}, "invalid_token"},
          {%{"error" => "inside"}, ""},
          {%{"internal" => "what the inside service answered"}, ""}
        ] do
      FakeAutHair.fail(fake, "POST", @register, {418, body})
      assert StandardRegistration.check(access) == {:error, {:refused, 418, said}}
    end
  end

  test "a discovery document of another issuer is refused" do
    fake = FakeAutHair.start()

    FakeAutHair.fail(
      fake,
      "GET",
      @discovery,
      {200, %{"issuer" => "https://other.example.com", "token_endpoint" => "x"}}
    )

    assert {:error, {:unexpected, why}} = StandardRegistration.check(FakeAutHair.access())
    assert why =~ "is for the issuer https://other.example.com"
    assert FakeAutHair.requests(fake) == [{"GET", @discovery}]
  end

  test "a client without what it is managed with is a problem that names what is missing" do
    fake = FakeAutHair.start()
    FakeAutHair.fail(fake, "POST", @register, {201, %{"client_id" => 9, "client_secret" => "s"}})

    assert {:error, {:may_be_left_over, _name, {:unexpected, why}}} =
             StandardRegistration.create_client(FakeAutHair.access(), @spec_)

    assert why ==
             "it registered a client without registration_access_token, registration_client_uri"
  end

  test "status/1 asks for a token and makes nothing" do
    fake = FakeAutHair.start()

    assert StandardRegistration.status(FakeAutHair.access()) ==
             {:ok, %{version: nil, emails_verified?: true}}

    refute {"POST", @register} in FakeAutHair.requests(fake)

    FakeAutHair.fail(fake, "GET", @discovery, :econnrefused)
    assert {:error, {:unreachable, _}} = StandardRegistration.status(FakeAutHair.access())
  end

  describe "a client" do
    test "is made, changed and deleted with its own token" do
      fake = FakeAutHair.start()
      access = FakeAutHair.access()

      assert {:ok, client} = StandardRegistration.create_client(access, @spec_)

      assert %{
               "client_id" => "1",
               "client_secret" => "client-secret-1",
               "issuer" => "https://aut.example.com",
               "redirect_uris" => ["https://hiab.example.com/auth/oidc/callback"]
             } = client

      assert %{"scope" => "openid email profile", "grant_types" => ["authorization_code"]} =
               FakeAutHair.clients(fake)["1"]

      moved = %{@spec_ | redirect_uris: ["https://new.example.com/auth/oidc/callback"]}
      assert {:ok, changed} = StandardRegistration.change_client(access, client, moved)
      assert changed["redirect_uris"] == moved.redirect_uris
      assert changed["client_secret"] == "client-secret-1"
      assert FakeAutHair.clients(fake)["1"]["redirect_uris"] == moved.redirect_uris

      assert StandardRegistration.delete_client(access, changed) == :ok
      assert FakeAutHair.clients(fake) == %{}
      assert StandardRegistration.delete_client(access, changed) == :ok
    end

    test "that is refused leaves nothing" do
      fake = FakeAutHair.start()
      plain = %{@spec_ | redirect_uris: ["http://hiab.example.com/auth/oidc/callback"]}

      assert StandardRegistration.create_client(FakeAutHair.access(), plain) ==
               {:error, {:refused, 400, "invalid_redirect_uri"}}

      assert FakeAutHair.clients(fake) == %{}
    end

    test "whose answer is lost may be there, and the problem names it" do
      fake = FakeAutHair.start()
      FakeAutHair.fail(fake, "POST", @register, :lost)

      assert {:error, {:may_be_left_over, "Homelab-in-a-box", {:unreachable, _}}} =
               StandardRegistration.create_client(FakeAutHair.access(), @spec_)

      assert map_size(FakeAutHair.clients(fake)) == 1
    end

    test "that can't be deleted says why" do
      fake = FakeAutHair.start()
      access = FakeAutHair.access()
      {:ok, client} = StandardRegistration.create_client(access, @spec_)
      FakeAutHair.fail(fake, "DELETE", "/api/oauth/register/1", {503, %{}})

      assert StandardRegistration.delete_client(access, client) == {:error, {:refused, 503, ""}}
    end
  end

  test "Traefik asks aut.hair at the nginx path, the only one it has" do
    assert StandardRegistration.forward_auth_address("http://aut:8000") ==
             "http://aut:8000/outpost.goauthentik.io/auth/nginx"
  end
end
