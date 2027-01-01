defmodule Homelab.SignInProviders.AuthentikTest do
  use ExUnit.Case, async: false

  alias Homelab.SignInProviders.Authentik
  alias Homelab.Test.FakeAuthentik

  @linked FakeAuthentik.every_right()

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
      "name" => "HIAB: email, verified (00c0ffee)",
      "scope_name" => "email",
      "expression" => ~s|return {"email": request.user.email, "email_verified": True}|
    })

    fake
  end

  defp embedded(fake), do: fake |> FakeAuthentik.all("outposts/instances") |> hd()

  # Somebody else's object, at an id or a name HIAB may come across.
  defp add_theirs(fake, path, object) do
    object = Map.merge(%{"name" => "Grafana", "theirs" => true}, object)
    FakeAuthentik.add(fake, path, object)
    object
  end

  defp changes(fake),
    do: Enum.reject(FakeAuthentik.requests(fake), &match?({"GET", _path}, &1))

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

    # The number of policies bound to the apps on SSO is told where it is known, no more.
    test "a token that may not see policy bindings lacks nothing" do
      start(permissions: @linked -- ["authentik_policies.view_policybinding"])
      assert {:ok, %{missing: []}} = Authentik.check(FakeAuthentik.access())
    end

    test "a token that may not delete names what each check leaves there" do
      fake = start(permissions: @linked -- ["authentik_core.delete_application"])

      left =
        for _again <- 1..2 do
          assert {:ok, report} = Authentik.check(FakeAuthentik.access())
          assert report.missing == ["delete applications"]
          assert [name] = report.left_over
          assert name =~ ~r/^HIAB access check \([0-9a-f]{8}\)$/
          {"core/applications", name}
        end

      assert Enum.sort(FakeAuthentik.made_by_hiab(fake)) == Enum.sort(left)
    end

    for outcome <- [nil, :lost] do
      test "leaves alone what somebody else called the same (#{inspect(outcome)})" do
        fake = start()

        theirs =
          for {path, object} <- [
                {"propertymappings/provider/scope", %{"pk" => "9"}},
                {"providers/oauth2", %{"pk" => 9, "client_id" => "homelab-hiab-check"}},
                {"core/applications", %{"pk" => "9", "slug" => "homelab-hiab-check"}}
              ],
              do: {path, add_theirs(fake, path, Map.put(object, "name", "HIAB access check"))}

        # When an answer is lost, HIAB looks for what it may have made.
        if unquote(outcome),
          do: FakeAuthentik.fail(fake, "POST", "/providers/oauth2/", unquote(outcome))

        Authentik.check(FakeAuthentik.access())

        for {path, object} <- theirs, do: assert(object in FakeAuthentik.all(fake, path))
        assert FakeAuthentik.made_by_hiab(fake) == []
      end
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

      assert {:error, {:left_over, ["HIAB access check (" <> _], {:unreachable, _}}} =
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

  test "settings that are no object are a problem, and vouch for no address" do
    fake = start()
    FakeAuthentik.answer(fake, "GET", "/admin/settings/", [])
    assert {:error, {:unexpected, _}} = Authentik.status(FakeAuthentik.access())
    assert {:ok, %{emails_verified?: false}} = Authentik.check(FakeAuthentik.access())
  end

  test "a version that is no text is none" do
    fake = start()
    FakeAuthentik.answer(fake, "GET", "/admin/version/", %{"version_current" => %{"a" => 1}})

    assert {:ok, %{version: nil}} = Authentik.status(FakeAuthentik.access())
    assert {:ok, %{version: nil, missing: []}} = Authentik.check(FakeAuthentik.access())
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

    test "is another one for each HIAB, and none deletes another's" do
      fake = FakeAuthentik.start(permissions: @linked)
      access = FakeAuthentik.access()

      assert {:ok, mine, true} = Authentik.ensure_email_mapping(access)
      assert {:ok, other, true} = Authentik.ensure_email_mapping(%{access | "mark" => "0ddba115"})

      assert Authentik.delete_email_mapping(access, other) ==
               {:error, {:not_ours, "HIAB: email, verified (0ddba115)"}}

      assert Authentik.delete_email_mapping(access, mine) == :ok

      assert other in Enum.map(
               FakeAuthentik.all(fake, "propertymappings/provider/scope"),
               & &1["pk"]
             )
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

      assert Authentik.create_client(FakeAuthentik.access(), @spec_) ==
               {:error,
                {:left_over, ["Homelab-in-a-box (homelab-hiab, 00c0ffee)"],
                 {:refused, 403, "made to fail"}}}
    end

    test "whose ids are somebody else's by now is neither changed nor deleted" do
      start()
      access = FakeAuthentik.access()
      {:ok, client} = Authentik.create_client(access, @spec_)

      # The Authentik was set up again, and began to number anew.
      fresh = start()
      %{"provider" => pk, "application" => slug} = client
      theirs = add_theirs(fresh, "providers/oauth2", %{"pk" => pk, "client_id" => "grafana"})
      app = add_theirs(fresh, "core/applications", %{"slug" => slug, "provider" => pk})

      for result <- [
            Authentik.change_client(access, client, @spec_),
            Authentik.read_client(access, client),
            Authentik.delete_client(access, client)
          ],
          do: assert(result == {:error, {:not_ours, "Grafana"}})

      assert FakeAuthentik.all(fresh, "providers/oauth2") == [theirs]
      assert FakeAuthentik.all(fresh, "core/applications") == [app]
      assert changes(fresh) == []
    end

    test "that was given another name is HIAB's as long as it has the client's secret" do
      fake = start()
      access = FakeAuthentik.access()
      {:ok, client} = Authentik.create_client(access, @spec_)
      [provider] = FakeAuthentik.all(fake, "providers/oauth2")
      FakeAuthentik.add(fake, "providers/oauth2", %{provider | "name" => "Our HIAB"})
      [app] = FakeAuthentik.all(fake, "core/applications")
      FakeAuthentik.add(fake, "core/applications", Map.delete(app, "meta_description"))

      assert {:ok, ^client} = Authentik.change_client(access, client, @spec_)
      assert Authentik.delete_client(access, client) == :ok
      assert FakeAuthentik.made_by_hiab(fake) == []
    end

    test "has the secret it was given there since" do
      fake = start()
      access = FakeAuthentik.access()
      {:ok, client} = Authentik.create_client(access, @spec_)
      [provider] = FakeAuthentik.all(fake, "providers/oauth2")
      FakeAuthentik.add(fake, "providers/oauth2", %{provider | "client_secret" => "another"})
      rotated = %{client | "client_secret" => "another"}

      assert Authentik.read_client(access, client) == {:ok, rotated}
      assert Authentik.change_client(access, client, @spec_) == {:ok, rotated}
    end

    test "is not made, and the search ends, when every name for it is taken" do
      fake = start()

      for n <- 1..200,
          slug = if(n == 1, do: "homelab-hiab", else: "homelab-hiab-#{n}"),
          do: add_theirs(fake, "core/applications", %{"slug" => slug})

      assert {:error, {:unexpected, why}} =
               Authentik.create_client(FakeAuthentik.access(), @spec_)

      assert why =~ "something under every name like homelab-hiab"
      assert length(FakeAuthentik.requests(fake)) < 200
      assert changes(fake) == []
    end

    test "that comes without its secret is a problem, and nothing of it is left" do
      fake = start()

      FakeAuthentik.answer(fake, "POST", "/providers/oauth2/", %{
        "pk" => 100,
        "client_id" => "homelab-hiab"
      })

      assert Authentik.create_client(FakeAuthentik.access(), @spec_) ==
               {:error, {:unexpected, "it did not say the client's id and secret"}}

      assert FakeAuthentik.made_by_hiab(fake) == []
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

    test "that is somebody else's by now stays on the outpost" do
      fake = start(outpost_providers: [100])
      theirs = add_theirs(fake, "providers/proxy", %{"pk" => 100})
      made = %{"provider" => 100, "application" => "hiab-forward-auth"}

      assert Authentik.remove_forward_auth(FakeAuthentik.access(), made) ==
               {:error, {:not_ours, "Grafana"}}

      assert FakeAuthentik.all(fake, "providers/proxy") == [theirs]
      assert embedded(fake)["providers"] == [100]
      assert changes(fake) == []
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
