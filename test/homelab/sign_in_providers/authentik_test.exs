defmodule Homelab.SignInProviders.AuthentikTest do
  use ExUnit.Case, async: false

  alias Homelab.SignInProviders.Authentik
  alias Homelab.Test.FakeAuthentik

  @linked Authentik.permissions() ++
            ~w(authentik_providers_oauth2.add_scopemapping
               authentik_providers_oauth2.delete_scopemapping)

  @spec_ %{
    name: "Homelab-in-a-box",
    slug: "homelab-hiab",
    redirect_uris: ["https://hiab.example.com/auth/oidc/callback"],
    post_logout_redirect_uris: ["https://hiab.example.com/login"],
    verified_emails?: true
  }

  @domain %{external_host: "https://auth.example.com", cookie_domain: "example.com"}

  defp start(opts \\ []) do
    fake = FakeAuthentik.start(Keyword.put_new(opts, :permissions, @linked))

    FakeAuthentik.add(fake, "propertymappings/provider/scope", %{
      "pk" => "mapping-hiab",
      "name" => "HIAB: email, verified",
      "scope_name" => "email",
      "expression" => ~s|return {"email": request.user.email, "email_verified": True}|
    })

    fake
  end

  defp embedded(fake), do: fake |> FakeAuthentik.all("outposts/instances") |> hd()

  describe "check/1" do
    test "a token with every right lacks nothing, and nothing is left there" do
      fake = start()

      assert {:ok, report} = Authentik.check(FakeAuthentik.access())
      assert %{version: "2026.11.1", missing: [], left_over: [], emails_verified?: true} = report
      assert FakeAuthentik.made_by_hiab(fake) == []
      assert embedded(fake)["providers"] == []
    end

    test "the flows and keys Authentik comes with are first" do
      start()

      assert {:ok, %{flows: {sign_in, sign_out}, keys: keys}} =
               Authentik.check(FakeAuthentik.access())

      assert [{"default-provider-authorization-implicit-consent", "flow-implicit"}, _] = sign_in
      assert [{"default-provider-invalidation-flow", "flow-provider-invalidation"}, _] = sign_out
      assert [{"authentik Self-signed Certificate", "key-self-signed"}, _] = keys
    end

    for {permission, missing} <- [
          {"authentik_providers_oauth2.view_oauth2provider", ["see OAuth2 providers"]},
          {"authentik_providers_oauth2.add_oauth2provider", ["create OAuth2 providers"]},
          {"authentik_providers_oauth2.change_oauth2provider", ["change OAuth2 providers"]},
          {"authentik_providers_proxy.view_proxyprovider", ["see proxy providers"]},
          {"authentik_providers_proxy.add_proxyprovider", ["create proxy providers"]},
          {"authentik_providers_proxy.change_proxyprovider", ["change proxy providers"]},
          {"authentik_core.view_application", ["see applications"]},
          {"authentik_core.add_application", ["create applications"]},
          {"authentik_core.change_application", ["change applications"]},
          {"authentik_providers_oauth2.view_scopemapping", ["see property mappings"]},
          {"authentik_providers_oauth2.add_scopemapping", ["create property mappings"]},
          {"authentik_outposts.view_outpost", ["see outposts"]},
          {"authentik_outposts.change_outpost", ["change outposts"]},
          {"authentik_flows.view_flow", ["see flows"]},
          {"authentik_crypto.view_certificatekeypair", ["see certificates"]},
          {"authentik_rbac.view_system_settings", ["see the system settings"]}
        ] do
      test "a token without #{permission} is told so" do
        fake = start(permissions: @linked -- [unquote(permission)])

        assert {:ok, %{missing: unquote(missing), left_over: []}} =
                 Authentik.check(FakeAuthentik.access())

        assert FakeAuthentik.made_by_hiab(fake) == []
      end
    end

    test "a token that may not delete names what it leaves there, and finds it the next time" do
      fake = start(permissions: @linked -- ["authentik_core.delete_application"])

      for _again <- 1..2 do
        assert {:ok, report} = Authentik.check(FakeAuthentik.access())
        assert report.missing == ["delete applications"]
        assert report.left_over == ["HIAB access check"]
      end

      assert FakeAuthentik.made_by_hiab(fake) == [{"core/applications", "HIAB access check"}]
    end

    test "a token that may do nothing is told everything it can't do" do
      start(permissions: [])
      assert {:ok, %{missing: missing}} = Authentik.check(FakeAuthentik.access())

      for right <- ["see flows", "create applications", "create property mappings"],
          do: assert(right in missing)
    end

    test "a wrong token is a problem" do
      start()

      assert Authentik.check(%{FakeAuthentik.access() | "token" => "no"}) ==
               {:error, {:refused, 403, "Token invalid/expired"}}
    end

    test "an Authentik that fails halfway is a problem, and nothing is left" do
      fake = start()
      FakeAuthentik.fail(fake, "POST", "/providers/proxy/", 500)

      assert Authentik.check(FakeAuthentik.access()) ==
               {:error, {:refused, 500, "made to fail"}}

      assert FakeAuthentik.made_by_hiab(fake) == []
    end

    test "an Authentik that fails to delete says what is left there" do
      fake = start()
      FakeAuthentik.fail(fake, "DELETE", "/providers/oauth2/", :timeout)

      assert {:error, {:left_over, ["HIAB access check"], {:unreachable, _}}} =
               Authentik.check(FakeAuthentik.access())
    end

    test "emails people can change themselves are not verified" do
      fake = start()
      FakeAuthentik.put_settings(fake, %{"default_user_change_email" => true})

      assert {:ok, %{emails_verified?: false}} = Authentik.check(FakeAuthentik.access())
      assert {:ok, %{emails_verified?: false}} = Authentik.status(FakeAuthentik.access())
    end
  end

  test "status/1 says which version answers, and makes nothing" do
    fake = start()

    assert Authentik.status(FakeAuthentik.access()) ==
             {:ok, %{version: "2026.11.1", emails_verified?: true}}

    assert Enum.all?(FakeAuthentik.requests(fake), &match?({"GET", _}, &1))

    FakeAuthentik.fail(fake, "GET", "/admin/settings/", :econnrefused)
    assert {:error, {:unreachable, _}} = Authentik.status(FakeAuthentik.access())
  end

  describe "the email mapping" do
    test "is made once" do
      fake = FakeAuthentik.start(permissions: @linked)
      access = FakeAuthentik.access()

      assert {:ok, pk, true} = Authentik.ensure_email_mapping(access)
      assert {:ok, ^pk, false} = Authentik.ensure_email_mapping(access)
      assert Authentik.delete_email_mapping(access, pk) == :ok
      assert length(FakeAuthentik.all(fake, "propertymappings/provider/scope")) == 3
    end

    test "HIAB's own account may not make it" do
      FakeAuthentik.start()

      assert {:error, {:refused, 403, _}} =
               Authentik.ensure_email_mapping(FakeAuthentik.access())
    end
  end

  describe "a client" do
    test "is an OAuth2 provider and its application, changed and deleted by their ids" do
      fake = start()
      access = FakeAuthentik.access()

      assert {:ok, client} = Authentik.create_client(access, @spec_)

      assert %{
               "client_id" => "homelab-hiab",
               "client_secret" => "client-secret-100",
               "issuer" => "https://auth.example.com/application/o/homelab-hiab/"
             } = client

      assert [provider] = FakeAuthentik.all(fake, "providers/oauth2")

      assert provider["redirect_uris"] == [
               %{
                 "matching_mode" => "strict",
                 "url" => "https://hiab.example.com/auth/oidc/callback"
               },
               %{
                 "matching_mode" => "strict",
                 "url" => "https://hiab.example.com/login",
                 "redirect_uri_type" => "logout"
               }
             ]

      assert provider["property_mappings"] == ~w(mapping-openid mapping-profile mapping-hiab)
      assert provider["signing_key"] == "key-self-signed"
      assert [%{"provider" => 100}] = FakeAuthentik.all(fake, "core/applications")

      unverified = %{@spec_ | verified_emails?: false}
      assert {:ok, ^client} = Authentik.change_client(access, client, unverified)
      assert [changed] = FakeAuthentik.all(fake, "providers/oauth2")
      assert changed["property_mappings"] == ~w(mapping-openid mapping-profile mapping-email)

      assert Authentik.delete_client(access, client) == :ok
      assert FakeAuthentik.made_by_hiab(fake) == []
      assert Authentik.delete_client(access, client) == :ok
    end

    test "leaves somebody else's client of the same name alone" do
      fake = start()

      theirs = %{
        "slug" => "homelab-hiab",
        "name" => "Theirs",
        "provider" => 7,
        "theirs" => true
      }

      FakeAuthentik.add(fake, "core/applications", theirs)

      assert {:ok, %{"client_id" => "homelab-hiab-2"} = client} =
               Authentik.create_client(FakeAuthentik.access(), @spec_)

      assert Authentik.delete_client(FakeAuthentik.access(), client) == :ok
      assert FakeAuthentik.all(fake, "core/applications") == [theirs]
    end

    for {method, path, outcome} <- [
          {"GET", "/propertymappings/", 403},
          {"GET", "/core/applications/homelab-hiab/", 500},
          {"POST", "/providers/oauth2/", 403},
          {"POST", "/providers/oauth2/", :econnrefused},
          {"POST", "/providers/oauth2/", :lost},
          {"POST", "/core/applications/", 403},
          {"POST", "/core/applications/", :lost}
        ] do
      test "leaves nothing when #{method} #{path} is #{outcome}" do
        fake = start()
        FakeAuthentik.fail(fake, unquote(method), unquote(path), unquote(outcome))

        assert {:error, problem} = Authentik.create_client(FakeAuthentik.access(), @spec_)
        refute match?({:left_over, _, _}, problem)
        assert FakeAuthentik.made_by_hiab(fake) == []
      end
    end

    test "names what it could not delete again" do
      fake = start()
      FakeAuthentik.fail(fake, "POST", "/core/applications/", 403)
      FakeAuthentik.fail(fake, "DELETE", "/providers/oauth2/", 500)

      assert {:error, {:left_over, ["Homelab-in-a-box (homelab-hiab)"], {:refused, 403, _}}} =
               Authentik.create_client(FakeAuthentik.access(), @spec_)
    end

    test "needs the mappings Authentik comes with" do
      fake = FakeAuthentik.start(permissions: @linked)

      assert {:error, {:unexpected, "it has no mapping for email"}} =
               Authentik.create_client(
                 Map.delete(FakeAuthentik.access(), "email_mapping"),
                 @spec_
               )

      assert FakeAuthentik.made_by_hiab(fake) == []
    end
  end

  describe "forward auth" do
    test "is one provider for the whole domain, next to what is on the outpost" do
      fake = start(outpost_providers: [7])
      access = FakeAuthentik.access()

      assert {:ok, made} = Authentik.add_forward_auth(access, @domain)

      assert [
               %{
                 "mode" => "forward_domain",
                 "external_host" => "https://auth.example.com",
                 "cookie_domain" => "example.com"
               }
             ] = FakeAuthentik.all(fake, "providers/proxy")

      assert embedded(fake)["providers"] == [7, 100]

      assert Authentik.remove_forward_auth(access, made) == :ok
      assert embedded(fake)["providers"] == [7]
      assert FakeAuthentik.made_by_hiab(fake) == []
      assert Authentik.remove_forward_auth(access, made) == :ok
      assert embedded(fake)["providers"] == [7]
    end

    for {method, path, outcome} <- [
          {"GET", "/outposts/instances/", 403},
          {"POST", "/providers/proxy/", :lost},
          {"POST", "/core/applications/", 500},
          {"PATCH", "/outposts/instances/", 403}
        ] do
      test "leaves nothing when #{method} #{path} is #{outcome}" do
        fake = start(outpost_providers: [7])
        FakeAuthentik.fail(fake, unquote(method), unquote(path), unquote(outcome))

        assert {:error, problem} = Authentik.add_forward_auth(FakeAuthentik.access(), @domain)
        refute match?({:left_over, _, _}, problem)
        assert FakeAuthentik.made_by_hiab(fake) == []
        assert embedded(fake)["providers"] == [7]
      end
    end
  end

  describe "the account HIAB makes at an Authentik it installs" do
    setup do
      fake = FakeAuthentik.start()
      first = %{"address" => "https://auth.example.com", "token" => FakeAuthentik.first_token()}
      {:ok, fake: fake, first: first}
    end

    test "has HIAB's permissions and no password", %{fake: fake, first: first} do
      assert {:ok, token} = Authentik.make_account(first)
      assert {:ok, ^token} = Authentik.make_account(first)

      assert [%{"permissions" => permissions}] = FakeAuthentik.all(fake, "rbac/roles")
      assert permissions == Authentik.permissions()

      refute Enum.any?(
               FakeAuthentik.all(fake, "core/tokens"),
               &(&1["identifier"] =~ "password")
             )

      assert {:ok, _} =
               Authentik.status(%{"address" => "https://auth.example.com", "token" => token})
    end

    test "says what stopped it", %{fake: fake, first: first} do
      FakeAuthentik.fail(fake, "POST", "/core/users/service_account/", :timeout)
      assert {:error, {:unreachable, _}} = Authentik.make_account(first)
    end

    test "outlives the first token", %{first: first} do
      {:ok, token} = Authentik.make_account(first)

      assert Authentik.delete_first_token(first) == :ok
      assert {:error, {:refused, 403, _}} = Authentik.check(first)
      assert Authentik.delete_first_token(first) == :ok
      assert {:ok, _} = Authentik.status(%{first | "token" => token})
    end

    test "a first token that can't be deleted is a problem", %{fake: fake, first: first} do
      FakeAuthentik.fail(fake, "DELETE", "/core/tokens/", 500)
      assert {:error, {:refused, 500, _}} = Authentik.delete_first_token(first)
    end

    test "a first token that still works afterwards is a problem", %{fake: fake, first: first} do
      FakeAuthentik.fail(fake, "DELETE", "/core/tokens/", 204)

      assert {:error, {:unexpected, why}} = Authentik.delete_first_token(first)
      assert why =~ "still works"
    end
  end
end
