defmodule Homelab.Deployments.SsoWithoutProviderTest do
  @moduledoc "An app can only be put on SSO where something answers for it."
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.{Config, Deployments, Settings, SignInProvider}
  alias Homelab.Deployments.SpecBuilder

  @by_hand "http://authelia:9091/api/verify"

  defp attrs(access) do
    %{
      tenant_id: insert(:tenant).id,
      app_template_id: insert(:app_template, exposure_mode: :private).id,
      domain: "app.example.com",
      exposure_mode_override: access
    }
  end

  defp refusal({:error, changeset}), do: errors_on(changeset)[:exposure_mode_override]
  defp refusal({:ok, _deployment}), do: nil

  defp on_sso(attrs \\ []) do
    insert(
      :deployment,
      Keyword.merge([exposure_mode_override: "sso_protected", domain: "app.example.com"], attrs)
    )
  end

  defp forward_auth_address(deployment) do
    {:ok, %{labels: labels}} =
      deployment.id |> Deployments.get_deployment!() |> SpecBuilder.build()

    Enum.find_value(labels, fn {key, value} ->
      if String.ends_with?(key, ".forwardauth.address"), do: value
    end)
  end

  describe "without a provider" do
    test "a new app on SSO is refused, and says why" do
      assert [why] = refusal(Deployments.create_deployment(attrs("sso_protected")))
      assert why =~ "There is no sign-in provider. Install or link one in Settings"
      assert Repo.aggregate(Deployments.Deployment, :count) == 0
    end

    test "so is one whose template is on SSO" do
      template = insert(:app_template, exposure_mode: :sso_protected)
      attrs = %{attrs(nil) | app_template_id: template.id}
      assert [_why] = refusal(Deployments.create_deployment(attrs))
    end

    test "other access is not" do
      for access <- ["private", "public", "service"],
          do: assert({:ok, _} = Deployments.create_deployment(attrs(access)))
    end

    test "an app can't be moved to it" do
      {:ok, app} = Deployments.create_deployment(attrs("private"))

      change = %{exposure_mode_override: "sso_protected"}
      assert [_why] = refusal(Deployments.update_deployment(app, change))
      assert Repo.reload!(app).exposure_mode_override == "private"
    end

    test "an app that is on it can be changed, and taken off it" do
      app = on_sso()

      assert {:ok, app} = Deployments.update_deployment(app, %{status: :stopped})
      assert {:ok, app} = Deployments.update_deployment(app, %{env: %{"A" => "b"}})
      assert {:ok, app} = Deployments.update_deployment(app, %{domain: "moved.example.com"})
      assert {:ok, _} = Deployments.update_deployment(app, %{exposure_mode_override: "private"})
    end
  end

  # As an install looks after the upgrade: the address was set by hand, and no provider is
  # linked.
  describe "with a forward auth address set by hand" do
    setup do
      Settings.set("forward_auth_address", @by_hand)
      :ok
    end

    test "apps on SSO keep asking it" do
      assert SignInProvider.current() == nil
      assert forward_auth_address(on_sso()) == @by_hand
    end

    test "apps can be put on SSO, at any domain" do
      assert {:ok, _} = Deployments.create_deployment(attrs("sso_protected"))

      elsewhere = %{attrs("sso_protected") | domain: "app.example.org"}
      assert {:ok, app} = Deployments.create_deployment(elsewhere)
      assert {:ok, _} = Deployments.update_deployment(app, %{domain: "other.example.net"})
    end
  end

  describe "with an Authentik that covers the base domain" do
    setup do
      address = "https://auth.example.com/outpost.goauthentik.io/auth/traefik"

      :ok =
        SignInProvider.use_provider(%{
          "kind" => "authentik",
          "access" => %{"address" => "https://auth.example.com", "token" => "t"},
          "client" => %{"issuer" => "i", "client_id" => "c", "client_secret" => "s"},
          "forward_auth" => %{"address" => address, "domain" => "example.com"}
        })

      assert Config.forward_auth_address() == address
      :ok
    end

    test "an app elsewhere is refused, and so is moving one there" do
      elsewhere = %{attrs("sso_protected") | domain: "app.example.org"}
      assert [why] = refusal(Deployments.create_deployment(elsewhere))
      assert why == "Authentik checks apps under example.com, not app.example.org."

      assert {:ok, app} = Deployments.create_deployment(attrs("sso_protected"))
      assert [_] = refusal(Deployments.update_deployment(app, %{domain: "app.example.org"}))

      also = %{additional_domains: [%{"host" => "app.example.org"}]}
      assert [_] = refusal(Deployments.update_deployment(app, also))
    end
  end
end
