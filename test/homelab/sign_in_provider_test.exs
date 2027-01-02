defmodule Homelab.SignInProviderTest do
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory
  import Mox

  alias Homelab.{Accounts, Config, Deployments, RefusedSettingWrites, Settings, SignInProvider}
  alias Homelab.Auth.KnownIssuer
  alias Homelab.SignInProviders.Authentik
  alias Homelab.Test.{FakeAutHair, FakeAuthentik}

  setup :set_mox_global

  setup do
    Settings.set("base_domain", "example.com")
    :ok
  end

  @authentik %{"address" => "https://auth.example.com/", "token" => "hiab-token"}
  @aut_hair %{
    "address" => "https://aut.example.com",
    "client_id" => "7",
    "client_secret" => "secret"
  }

  defp authentik(opts \\ []),
    do: FakeAuthentik.start(Keyword.put_new(opts, :permissions, FakeAuthentik.every_right()))

  defp linked(_context \\ %{}) do
    fake = authentik()
    {:ok, provider} = SignInProvider.link("authentik", @authentik)
    %{fake: fake, provider: provider}
  end

  # Somebody signed in at the provider that waits for it.
  defp confirm(userinfo, user),
    do: SignInProvider.confirm(userinfo, user, SignInProvider.pending()["client"])

  defp mappings(fake), do: length(FakeAuthentik.all(fake, "propertymappings/provider/scope"))

  defp clean?(fake),
    do: FakeAuthentik.made_by_hiab(fake) == [] and mappings(fake) == 3

  describe "check/2" do
    test "returns the access with what the operator left out" do
      authentik()

      assert {:ok, access, %{missing: []}} = SignInProvider.check("authentik", @authentik)

      assert access == %{
               "address" => "https://auth.example.com",
               "token" => "hiab-token",
               "authorization_flow" => "flow-implicit",
               "invalidation_flow" => "flow-provider-invalidation",
               "signing_key" => "key-self-signed"
             }
    end

    test "keeps the flow the operator chose, and refuses one that isn't there" do
      authentik()

      chosen = Map.put(@authentik, "authorization_flow", "flow-explicit")
      assert {:ok, access, _} = SignInProvider.check("authentik", chosen)
      assert access["authorization_flow"] == "flow-explicit"

      gone = Map.put(@authentik, "authorization_flow", "gone")

      assert SignInProvider.check("authentik", gone) ==
               {:error, {:not_there, "sign-in flow"}}
    end

    test "names what the token may not do" do
      missing = ["authentik_core.add_application", "authentik_outposts.change_outpost"]
      authentik(permissions: FakeAuthentik.every_right() -- missing)

      assert {:error, reason} = SignInProvider.check("authentik", @authentik)
      text = SignInProvider.describe(reason, "Authentik")
      assert text == "Authentik does not let this access change outposts, create applications."
    end

    test "says what it could not delete again" do
      authentik(permissions: FakeAuthentik.every_right() -- ["authentik_core.delete_application"])

      assert {:error, reason} = SignInProvider.check("authentik", @authentik)
      text = SignInProvider.describe(reason, "Authentik")
      assert text =~ "delete applications"
      assert text =~ "HIAB could not delete what it made there to find out: HIAB access check ("
    end

    test "writes the host as Authentik does, whatever the capitals and the port say" do
      authentik()

      for {typed, address} <- [
            {"https://Auth.Example.com:443/", "https://auth.example.com"},
            {"HTTPS://AUTH.example.com", "https://auth.example.com"},
            {"https://auth.example.com:8443", "https://auth.example.com:8443"}
          ] do
        attrs = %{@authentik | "address" => typed}
        assert {:ok, %{"address" => ^address}, _} = SignInProvider.check("authentik", attrs)
      end
    end

    test "sends nothing to an address that is not https" do
      fake = authentik()

      for address <- ["http://auth.example.com", "auth.example.com", "https://", "ftp://x"] do
        assert SignInProvider.check("authentik", %{@authentik | "address" => address}) ==
                 {:error, :invalid_address}
      end

      assert SignInProvider.check("authentik", %{"address" => "https://auth.example.com"}) ==
               {:error, {:blank, ["token"]}}

      assert FakeAuthentik.requests(fake) == []
    end
  end

  describe "linking Authentik" do
    test "makes HIAB's client and forward auth, and waits for somebody to sign in there" do
      Settings.set("oidc_issuer", "https://old.example.com")
      %{fake: fake, provider: provider} = linked()

      assert SignInProvider.current() == provider
      assert provider["client"]["client_id"] == "homelab-hiab"
      assert provider["version"] == "2026.11.1"
      assert provider["forward_auth"]["domain"] == "example.com"
      assert SignInProvider.pending() == provider
      assert SignInProvider.redirect_registered?(provider)

      assert Config.forward_auth_address() ==
               "https://auth.example.com/outpost.goauthentik.io/auth/traefik"

      assert [%{"external_host" => "https://auth.example.com", "cookie_domain" => "example.com"}] =
               FakeAuthentik.all(fake, "providers/proxy")

      # HIAB signs people in as it did.
      assert Settings.get("oidc_issuer") == "https://old.example.com"
      assert Settings.get("oidc_client_id") == nil
    end

    test "keeps its secrets encrypted" do
      linked()
      row = Repo.get_by!(Settings.SystemSetting, key: "auth_provider")
      assert row.encrypted
      refute row.value =~ "hiab-token"
      refute is_map_key(Settings.export_all(), "auth_provider")
    end

    test "asks an Authentik that is an app here inside Docker" do
      insert(:deployment,
        domain: "auth.example.com",
        tenant: insert(:tenant, slug: "identity"),
        app_template: insert(:app_template, slug: "authentik", exposure_mode: :public)
      )

      linked()

      assert Config.forward_auth_address() ==
               "http://homelab_identity_authentik:9000/outpost.goauthentik.io/auth/traefik"
    end

    test "there is one provider at a time" do
      linked()
      assert SignInProvider.link("authentik", @authentik) == {:error, :linked}
      assert SignInProvider.describe(:linked, "Authentik") =~ "Unlink it first"
    end

    for {method, path, outcome} <- [
          {"GET", "/core/users/me/", :econnrefused},
          {"GET", "/core/users/me/", :timeout},
          {"GET", "/core/users/me/", 502},
          {"POST", "/propertymappings/", 500},
          {"POST", "/providers/oauth2/", :lost},
          {"POST", "/core/applications/", :timeout},
          {"POST", "/providers/proxy/", :timeout},
          {"PATCH", "/outposts/", 500}
        ],
        skip <- [0, 1] do
      test "#{outcome} at #{method} #{path} after #{skip} leaves nothing there or here" do
        fake = authentik()

        FakeAuthentik.fail(fake, unquote(method), unquote(path), unquote(outcome),
          after: unquote(skip),
          times: 1
        )

        case SignInProvider.link("authentik", @authentik) do
          # A path asked once answers a fault that waits for the second request never.
          {:ok, _} ->
            assert unquote(skip) == 1 and unquote(method) == "GET"

          {:error, problem} ->
            assert is_binary(SignInProvider.describe(problem, "Authentik"))
            assert clean?(fake)
            assert SignInProvider.current() == nil
            assert Config.forward_auth_address() == nil
        end
      end
    end

    test "a refused setting takes back what was made there" do
      fake = authentik()
      RefusedSettingWrites.refuse!(["forward_auth_address"])

      assert {:error, %Ecto.Changeset{} = refused} = SignInProvider.link("authentik", @authentik)
      assert SignInProvider.describe(refused, "Authentik") =~ "forward_auth_address was refused"
      assert clean?(fake)
      assert SignInProvider.current() == nil
    end

    test "names what could not be taken back" do
      fake = authentik()
      RefusedSettingWrites.refuse!(["forward_auth_address"])
      # The access check deletes two applications, and both clean-ups after it need one gone.
      FakeAuthentik.fail(fake, "DELETE", "/core/applications/", 500, after: 1)

      assert {:error, {:left_over, left_over, _} = problem} =
               SignInProvider.link("authentik", @authentik)

      assert left_over == ["the provider for forward auth", "the client homelab-hiab"]
      assert SignInProvider.describe(problem, "Authentik") =~ "the client homelab-hiab"
    end

    test "takes back what was made there when an answer is not what it should be" do
      fake = authentik()
      [outpost] = FakeAuthentik.all(fake, "outposts/instances")
      FakeAuthentik.add(fake, "outposts/instances", Map.delete(outpost, "providers"))

      assert {:error, {:unexpected, why}} = SignInProvider.link("authentik", @authentik)
      assert why == "it does not say what is on its embedded outpost"
      assert clean?(fake)
    end

    test "says neither on the page nor in the log what an exception has in it" do
      fake = authentik()
      FakeAuthentik.answer(fake, "GET", "/flows/instances/", %{"results" => "hiab-token"})

      log =
        capture_log(fn ->
          assert {:error, {:unexpected, why}} = SignInProvider.link("authentik", @authentik)
          assert why =~ ~r/^HIAB stopped with [A-Za-z.]+, and its log has the place$/
        end)

      assert log =~ "Sign-in provider: "
      assert log =~ "sign_in_providers/authentik.ex"
      refute log =~ "hiab-token"
      assert clean?(fake)
      assert SignInProvider.current() == nil
    end

    test "another HIAB linked there keeps everything it has" do
      fake = authentik()
      {:ok, first} = SignInProvider.link("authentik", @authentik)

      # A second HIAB, which knows nothing of the first.
      for key <- ~w(auth_provider forward_auth_address), do: Settings.delete(key)
      {:ok, second} = SignInProvider.link("authentik", @authentik)
      assert first["access"]["email_mapping"] != second["access"]["email_mapping"]

      :ok = SignInProvider.use_provider(first)
      assert SignInProvider.unlink() == :ok

      assert second["access"]["email_mapping"] in Enum.map(
               FakeAuthentik.all(fake, "propertymappings/provider/scope"),
               & &1["pk"]
             )

      :ok = SignInProvider.use_provider(second)
      assert SignInProvider.register_redirect() == :ok
      assert SignInProvider.unlink() == :ok
      assert clean?(fake)
    end
  end

  describe "linking aut.hair" do
    test "registers a client, and asks its one forward-auth path" do
      fake = FakeAutHair.start()

      assert {:ok, provider} = SignInProvider.link("aut_hair", @aut_hair)
      assert SignInProvider.name(provider) == "aut.hair"

      assert %{"1" => %{"client_name" => "Homelab-in-a-box"}} = FakeAutHair.clients(fake)

      assert Config.forward_auth_address() ==
               "https://aut.example.com/outpost.goauthentik.io/auth/nginx"
    end

    test "a client without the scope is refused, naming what it may not do" do
      fake = FakeAutHair.start(scopes: [])

      assert {:error, reason} = SignInProvider.link("aut_hair", @aut_hair)
      assert SignInProvider.describe(reason, "aut.hair") =~ "register clients"
      assert FakeAutHair.clients(fake) == %{}
    end

    test "a lost answer says what to look for" do
      fake = FakeAutHair.start()
      {:ok, _, _} = SignInProvider.check("aut_hair", @aut_hair)
      # The check is refused for want of metadata, so only the client is carried out.
      FakeAutHair.fail(fake, "POST", "/api/oauth/register", :lost)
      assert {:error, _} = SignInProvider.link("aut_hair", @aut_hair)
      assert SignInProvider.current() == nil
    end
  end

  describe "an aut.hair that is an app here" do
    setup do
      Process.put(:docker_client, Homelab.Mocks.DockerClient)
      previous = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      on_exit(fn -> Application.put_env(:homelab, :docker_client, previous) end)

      insert(:deployment,
        domain: "aut.example.com",
        additional_domains: [%{"host" => "login.example.net"}],
        tenant: insert(:tenant, slug: "identity"),
        app_template: insert(:app_template, slug: "aut-hair", exposure_mode: :public)
      )

      test = self()

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, {:not_found, %{}}} end)

      stub(Homelab.Mocks.DockerClient, :upload_archive, fn "homelab-traefik", "/dynamic", tar ->
        send(test, {:uploaded, tar})
        :ok
      end)

      :ok
    end

    test "is asked inside Docker, with the path closed to everybody else" do
      FakeAutHair.start()
      assert {:ok, _} = SignInProvider.link("aut_hair", @aut_hair)

      assert Config.forward_auth_address() ==
               "http://homelab_identity_aut-hair:8000/outpost.goauthentik.io/auth/nginx"

      assert_received {:uploaded, tar}
      assert tar =~ "(Host(`aut.example.com`) || Host(`login.example.net`)) && PathRegexp("

      assert SignInProvider.unlink() == :ok
      assert_received {:uploaded, tar}
      refute tar =~ "Host("
    end

    test "is not linked when Traefik does not take the route" do
      fake = FakeAutHair.start()

      stub(Homelab.Mocks.DockerClient, :upload_archive, fn _, _, _ -> {:error, :no_proxy} end)

      capture_log(fn ->
        assert {:error, problem} = SignInProvider.link("aut_hair", @aut_hair)
        assert SignInProvider.describe(problem, "aut.hair") =~ "Traefik did not take"
      end)

      assert FakeAutHair.clients(fake) == %{}
      assert SignInProvider.current() == nil
    end

    test "has its client deleted again when HIAB stops with an exception" do
      fake = FakeAutHair.start()
      stub(Homelab.Mocks.DockerClient, :upload_archive, fn _, _, _ -> raise "a secret" end)

      log =
        capture_log(fn ->
          assert {:error, problem} = SignInProvider.link("aut_hair", @aut_hair)
          assert SignInProvider.describe(problem, "aut.hair") =~ "HIAB stopped with RuntimeError"
        end)

      refute log =~ "a secret"
      assert FakeAutHair.clients(fake) == %{}
      assert SignInProvider.current() == nil
    end
  end

  describe "sso_refusal/1" do
    test "without a provider says what to do" do
      assert SignInProvider.sso_refusal(["app.example.com"]) =~ "no sign-in provider"
    end

    test "Authentik covers the base domain" do
      linked()
      assert SignInProvider.sso_refusal(["app.example.com", "example.com", nil]) == nil

      assert SignInProvider.sso_refusal(["app.example.com", "app.example.org"]) ==
               "Authentik checks apps under example.com, not app.example.org."

      assert SignInProvider.sso_refusal(["notexample.com"]) =~ "notexample.com"
    end

    test "aut.hair and an address set by hand are taken to cover everything" do
      Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
      assert SignInProvider.sso_refusal(["app.example.org"]) == nil

      Settings.delete("forward_auth_address")
      FakeAutHair.start()
      {:ok, _} = SignInProvider.link("aut_hair", @aut_hair)
      assert SignInProvider.sso_refusal(["app.example.org"]) == nil
    end

    test "an address set by hand after linking wins" do
      linked()
      Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
      assert SignInProvider.sso_refusal(["app.example.org"]) == nil
    end
  end

  test "of two links at once one is refused, and leaves nothing" do
    fake = authentik()

    results =
      for host <- ~w(one two) do
        attrs = %{@authentik | "address" => "https://#{host}.example.com"}
        Task.async(fn -> SignInProvider.link("authentik", attrs) end)
      end
      |> Task.await_many()

    assert [{:error, :linked}, {:ok, provider}] = Enum.sort(results)
    assert SignInProvider.current() == provider
    assert [_] = FakeAuthentik.all(fake, "providers/oauth2")
    assert [_] = FakeAuthentik.all(fake, "providers/proxy")
  end

  test "unlinking what somebody else has unlinked by then is done" do
    linked()
    assert SignInProvider.unlink() == :ok
    assert SignInProvider.unlink() == :ok
    assert SignInProvider.current() == nil
  end

  describe "the issuer HIAB's client has" do
    @client "https://auth.example.com/application/o/homelab-hiab/"

    test "is Authentik's root when that is the one of all its clients" do
      authentik(issuer_mode: "global")
      {:ok, %{"client" => client}} = SignInProvider.link("authentik", @authentik)

      assert client["issuer"] == @client
      assert SignInProvider.named_issuer(client) == "https://auth.example.com/"

      {:ok, _} = confirm(%{"sub" => "a", "email" => "kim@example.com"}, nil)
      assert Settings.get("oidc_issuer") == @client
      assert KnownIssuer.named(@client) == "https://auth.example.com/"
      assert {:ok, _} = KnownIssuer.discover(@client)
    end

    test "is the one of the client otherwise" do
      authentik()
      {:ok, %{"client" => client}} = SignInProvider.link("authentik", @authentik)
      assert SignInProvider.named_issuer(client) == @client
      refute is_map_key(client, "named_issuer")
    end

    test "is read again when it is linked again, for the client people sign in with" do
      fake = authentik()
      {:ok, _} = SignInProvider.link("authentik", @authentik)
      {:ok, _} = confirm(%{"sub" => "a", "email" => "kim@example.com"}, nil)
      assert KnownIssuer.named(@client) == @client

      FakeAuthentik.put_issuer_mode(fake, "global")
      assert {:error, {:another_issuer, _}} = KnownIssuer.discover(@client)

      :ok = SignInProvider.unlink()
      {:ok, provider} = SignInProvider.link("authentik", @authentik)
      assert SignInProvider.active?(provider)
      assert KnownIssuer.named(@client) == "https://auth.example.com/"
      assert {:ok, _} = KnownIssuer.discover(@client)
    end

    test "has to be readable, or nothing is linked" do
      fake = authentik()
      FakeAuthentik.fail(fake, "GET", "/.well-known/openid-configuration", 502)

      assert {:error, {:refused, 502, _}} = SignInProvider.link("authentik", @authentik)
      assert SignInProvider.current() == nil
      assert clean?(fake)
    end
  end

  describe "confirm/3" do
    setup :linked

    test "moves HIAB's sign-in to the provider", %{provider: provider} do
      Settings.set("oidc_issuer", "https://old.example.com")
      admin = insert(:user, sub: "old", email: "kim@example.com")

      assert {:ok, user} =
               confirm(%{"sub" => "new", "email" => "kim@example.com"}, admin)

      assert user.id == admin.id
      assert user.sub == "new"
      assert Settings.get("oidc_issuer") == provider["client"]["issuer"]
      assert Settings.get("oidc_client_id") == "homelab-hiab"
      assert Settings.get("oidc_client_secret") == provider["client"]["client_secret"]
      assert SignInProvider.active?(SignInProvider.current())
      assert SignInProvider.pending() == nil
    end

    test "an ID counts only at the issuer it came from" do
      Settings.set("oidc_issuer", "https://old.example.com")
      kim = insert(:user, sub: "1", email: "kim@example.com")
      lee = insert(:user, sub: "2", email: "lee@example.com")

      # Both number their people from 1.
      {:ok, moved} = confirm(%{"sub" => "1", "email" => "kim@example.com"}, kim)
      assert moved.id == kim.id

      assert Accounts.get_or_create_from_oidc(%{"sub" => "2", "email" => "max@example.net"}) ==
               {:error, :not_allowed}

      assert Repo.reload!(lee).email == "lee@example.com"
    end

    test "at the issuer HIAB has already, everybody keeps their ID", %{provider: provider} do
      # People leave the slash at the end out.
      Settings.set("oidc_issuer", String.trim_trailing(provider["client"]["issuer"], "/"))
      kim = insert(:user, sub: "1", email: "kim@example.com")
      lee = insert(:user, sub: "2", email: "lee@example.com")

      {:ok, _} = confirm(%{"sub" => "1", "email" => "kim@example.com"}, kim)
      assert Repo.reload!(lee).sub == "2"
    end

    test "moves nothing when the person is refused" do
      member = insert(:user, role: :member)

      assert confirm(%{"sub" => "new", "email" => "x@example.com"}, member) ==
               {:error, :not_admin}

      assert Settings.get("oidc_issuer") == nil
      assert SignInProvider.pending()
    end

    test "leaves the accounts alone when a setting is refused" do
      RefusedSettingWrites.refuse!(["oidc_client_id"])
      admin = insert(:user, sub: "old", email: "kim@example.com")

      assert {:error, %Ecto.Changeset{}} =
               confirm(%{"sub" => "new", "email" => "kim@example.com"}, admin)

      assert Repo.reload!(admin).sub == "old"
      assert SignInProvider.pending()
    end
  end

  describe "unlink/1" do
    setup :linked

    test "before anybody signed in there, deletes everything HIAB made", %{fake: fake} do
      assert SignInProvider.unlink() == :ok

      assert clean?(fake)
      assert SignInProvider.current() == nil
      assert SignInProvider.unlinked() == nil
      assert Config.forward_auth_address() == nil
    end

    test "leaves what others made there", %{fake: fake} do
      theirs = %{"pk" => 7, "name" => "Theirs", "client_id" => "theirs"}
      FakeAuthentik.add(fake, "providers/oauth2", theirs)

      assert SignInProvider.unlink() == :ok
      assert FakeAuthentik.all(fake, "providers/oauth2") == [theirs]
    end

    test "while HIAB signs people in there, goes on doing so", %{fake: fake} do
      {:ok, _} = confirm(%{"sub" => "a", "email" => "kim@example.com"}, nil)
      issuer = Settings.get("oidc_issuer")

      assert SignInProvider.unlink() == :ok
      assert Settings.get("oidc_issuer") == issuer
      assert FakeAuthentik.all(fake, "providers/proxy") == []
      assert [%{"client_id" => "homelab-hiab"}] = FakeAuthentik.all(fake, "providers/oauth2")

      # And linking it again takes that client up, without another sign-in.
      assert {:ok, provider} = SignInProvider.link("authentik", @authentik)
      assert SignInProvider.active?(provider)
      assert length(FakeAuthentik.all(fake, "providers/oauth2")) == 1
      assert SignInProvider.unlinked() == nil
    end

    test "a client that is gone by then is made again", %{fake: fake, provider: provider} do
      {:ok, _} = confirm(%{"sub" => "a", "email" => "kim@example.com"}, nil)
      :ok = SignInProvider.unlink()

      :ok = Authentik.delete_client(provider["access"], provider["client"])

      assert {:ok, provider} = SignInProvider.link("authentik", @authentik)
      refute SignInProvider.active?(provider)
      assert [_] = FakeAuthentik.all(fake, "providers/oauth2")
    end

    test "linked again after the sign-in was changed by hand, it waits for a sign-in" do
      {:ok, _} = confirm(%{"sub" => "a", "email" => "kim@example.com"}, nil)
      :ok = SignInProvider.unlink()

      Settings.set("oidc_issuer", "https://keycloak.example.com")
      Settings.set("oidc_client_id", "hiab")

      assert {:ok, provider} = SignInProvider.link("authentik", @authentik)
      refute SignInProvider.active?(provider)
      assert SignInProvider.pending() == provider
      assert Settings.get("oidc_issuer") == "https://keycloak.example.com"
    end

    test "linked again at an Authentik that was set up again, leaves what is there alone" do
      {:ok, _} = confirm(%{"sub" => "a", "email" => "kim@example.com"}, nil)
      %{"provider" => pk} = SignInProvider.current()["client"]
      :ok = SignInProvider.unlink()

      fresh = authentik()

      theirs = %{
        "pk" => pk,
        "name" => "Grafana",
        "client_id" => "grafana",
        "client_secret" => "theirs",
        "redirect_uris" => [%{"url" => "https://grafana.example.com/cb"}]
      }

      FakeAuthentik.add(fresh, "providers/oauth2", theirs)

      assert {:ok, provider} = SignInProvider.link("authentik", @authentik)
      assert theirs in FakeAuthentik.all(fresh, "providers/oauth2")
      assert provider["client"]["client_id"] == "homelab-hiab"
      assert provider["client"]["client_secret"] != "theirs"
    end

    test "a provider that refuses stays linked, unless its things are left", %{fake: fake} do
      FakeAuthentik.fail(fake, "PATCH", "/outposts/", :econnrefused)

      assert {:error, {:unreachable, _}} = SignInProvider.unlink()
      assert SignInProvider.current()
      assert Config.forward_auth_address()

      assert SignInProvider.unlink(leave: true) == :ok
      assert SignInProvider.current() == nil
      assert Config.forward_auth_address() == nil
    end

    test "keeps a forward auth address that was set by hand since" do
      Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
      assert SignInProvider.unlink() == :ok
      assert Config.forward_auth_address() == "http://authelia:9091/api/verify"
    end
  end

  describe "refresh/0" do
    setup :linked

    defp email_mapping(fake) do
      [%{"property_mappings" => mappings}] = FakeAuthentik.all(fake, "providers/oauth2")
      List.last(mappings)
    end

    test "stops saying addresses are verified once people can change them", %{fake: fake} do
      FakeAuthentik.put_settings(fake, %{"default_user_change_email" => true})

      assert {:ok, %{"emails_verified" => false}} = SignInProvider.refresh()
      assert email_mapping(fake) == "mapping-email"
      refute SignInProvider.vouches_for_emails?()

      FakeAuthentik.put_settings(fake, %{"default_user_change_email" => false})
      assert {:ok, %{"emails_verified" => true}} = SignInProvider.refresh()
      refute email_mapping(fake) == "mapping-email"
      assert SignInProvider.vouches_for_emails?()
    end

    test "signs in with the client's secret it has there now", %{fake: fake} do
      {:ok, _} = confirm(%{"sub" => "a", "email" => "kim@example.com"}, nil)
      [client] = FakeAuthentik.all(fake, "providers/oauth2")
      FakeAuthentik.add(fake, "providers/oauth2", %{client | "client_secret" => "rotated"})

      assert {:ok, provider} = SignInProvider.refresh()
      assert provider["client"]["client_secret"] == "rotated"
      assert Settings.get("oidc_client_secret") == "rotated"
      assert SignInProvider.active?(provider)
    end

    test "leaves the secret of a sign-in elsewhere as it is", %{fake: fake} do
      Settings.set("oidc_client_secret", "of-the-one-before")
      [client] = FakeAuthentik.all(fake, "providers/oauth2")
      FakeAuthentik.add(fake, "providers/oauth2", %{client | "client_secret" => "rotated"})

      assert {:ok, %{"client" => %{"client_secret" => "rotated"}}} = SignInProvider.refresh()
      assert Settings.get("oidc_client_secret") == "of-the-one-before"
    end

    test "says so when the client is somebody else's by now", %{provider: provider} do
      fresh = authentik()
      pk = provider["client"]["provider"]
      FakeAuthentik.add(fresh, "providers/oauth2", %{"pk" => pk, "name" => "Grafana"})

      assert {:error, {:not_ours, "Grafana"} = problem} = SignInProvider.refresh()
      assert SignInProvider.describe(problem, "Authentik") =~ "HIAB left it as it is."
    end

    test "says why it does not answer, and changes nothing", %{fake: fake, provider: provider} do
      FakeAuthentik.fail(fake, "GET", "/admin/settings/", :timeout)

      assert {:error, {:unreachable, _}} = SignInProvider.refresh()
      refute SignInProvider.vouches_for_emails?()
      assert SignInProvider.current() == provider
    end
  end

  test "register_redirect/0 registers the address HIAB has now" do
    %{fake: fake, provider: provider} = linked()

    moved = put_in(provider["client"]["redirect_uris"], ["https://old.example.com/cb"])
    :ok = SignInProvider.use_provider(moved)
    refute SignInProvider.redirect_registered?(SignInProvider.current())

    assert SignInProvider.register_redirect() == :ok
    assert SignInProvider.redirect_registered?(SignInProvider.current())
    assert [%{"redirect_uris" => [%{"url" => url}]}] = FakeAuthentik.all(fake, "providers/oauth2")
    assert url == SignInProvider.redirect_uri()
  end

  test "a client secret that an update changed is the one HIAB signs in with" do
    fake = FakeAutHair.start()
    {:ok, %{"client" => client}} = SignInProvider.link("aut_hair", @aut_hair)
    {:ok, _} = confirm(%{"sub" => "1", "email" => "kim@example.com"}, nil)

    FakeAutHair.fail(
      fake,
      "PUT",
      "/api/oauth/register/#{client["client_id"]}",
      {200, %{client | "client_secret" => "rotated"}}
    )

    assert SignInProvider.register_redirect() == :ok
    assert SignInProvider.current()["client"]["client_secret"] == "rotated"
    assert Settings.get("oidc_client_secret") == "rotated"
  end

  describe "the admin's first password" do
    setup do
      %{provider: provider} = linked()

      :ok =
        SignInProvider.use_provider(
          Map.merge(provider, %{
            "admin_password" => "first",
            "installed_by" => SignInProvider.browser_hash("browser")
          })
        )

      %{provider: SignInProvider.current()}
    end

    test "is kept until somebody has signed in there", %{provider: provider} do
      assert SignInProvider.admin_password(provider) == "first"
      {:ok, _} = confirm(%{"sub" => "a", "email" => "kim@example.com"}, nil)
      assert SignInProvider.admin_password(SignInProvider.current()) == nil
      refute is_map_key(SignInProvider.current(), "installed_by")
    end

    test "is for the browser that started the install, and for administrators", context do
      shows? = &SignInProvider.shows_admin_password?(context.provider, &1, &2)
      {:ok, breakglass} = Accounts.get_or_create_breakglass_admin()

      assert shows?.(nil, "browser")
      assert shows?.(breakglass, "another")
      refute shows?.(nil, "another")
      refute shows?.(nil, nil)
      refute shows?.(insert(:user, role: :member), "another")
    end
  end

  test "on_sso/1 names the addresses of apps on SSO the provider would not check" do
    Settings.set("forward_auth_address", "http://auth:9000/check")
    sso = [exposure_mode_override: "sso_protected", external_id: "a"]
    insert(:deployment, [domain: "app.example.com"] ++ sso)

    insert(
      :deployment,
      [domain: "b.example.com", additional_domains: [%{"host" => "app.example.org"}]] ++ sso
    )

    assert %{apps: [_, _], outside: ["app.example.org"]} = SignInProvider.on_sso("authentik")
    assert %{apps: [_, _], outside: []} = SignInProvider.on_sso("aut_hair")
  end

  describe "redeploy_apps/0" do
    setup do
      Settings.set("forward_auth_address", "http://auth:9000/check")
      :ok
    end

    defp app(attrs),
      do: insert(:deployment, Keyword.put_new(attrs, :exposure_mode_override, "sso_protected"))

    test "deploys the apps on SSO that run, and no others" do
      on_sso = app(external_id: "a", status: :running)
      app(external_id: nil)
      app(external_id: "b", exposure_mode_override: "private")

      assert SignInProvider.redeploy_apps() == {1, []}
      assert Deployments.Releases.active_release_driving(on_sso.id)
    end

    test "counts an app that is busy as refused, with the reason" do
      busy = app(external_id: "a", status: :running)
      app(tenant: busy.tenant, external_id: "b")
      {:ok, release} = Deployments.reconverge_release(busy)
      release |> Ecto.Changeset.change(status: :rolling_back) |> Repo.update!()

      log =
        capture_log(fn ->
          assert {1, [{refused, {:release_in_flight, _}}]} = SignInProvider.redeploy_apps()
          assert refused.id == busy.id
        end)

      assert log =~ "was not deployed again"
    end
  end
end
