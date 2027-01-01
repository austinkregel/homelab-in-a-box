defmodule HomelabWeb.SsoChoiceTest do
  @moduledoc """
  Everywhere an app's access is chosen, SSO can only be picked where something answers for
  it, and the screen says why when nothing does.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments.Deployment
  alias Homelab.{Repo, SignInProvider}

  @moduletag :capture_log
  @no_provider "There is no sign-in provider. Install or link one in Settings"

  setup :set_mox_global

  setup do
    previous = Application.get_env(:homelab, :application_catalogs)
    Application.put_env(:homelab, :application_catalogs, [])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, :application_catalogs, previous),
        else: Application.delete_env(:homelab, :application_catalogs)
    end)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:error, :not_found} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    :ok
  end

  # Authentik covers what is under example.com.
  defp link_authentik do
    :ok =
      SignInProvider.use_provider(%{
        "kind" => "authentik",
        "access" => %{"address" => "https://auth.example.com", "token" => "t"},
        "forward_auth" => %{
          "address" => "https://auth.example.com/outpost.goauthentik.io/auth/traefik",
          "domain" => "example.com"
        },
        "client" => %{"issuer" => "i", "client_id" => "c", "client_secret" => "s"}
      })
  end

  defp template(access),
    do: insert(:app_template, exposure_mode: access, ports: [%{"internal" => "80"}], volumes: [])

  describe "the wizard" do
    defp wizard(conn, template, step \\ "network") do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=#{step}&template_id=#{template.id}")
      view
    end

    defp domain(view, domain) do
      view
      |> form("#network-form", %{"network" => %{"domain" => domain}})
      |> render_change()
    end

    test "without a provider SSO can't be chosen, and says why", %{conn: conn} do
      view = wizard(conn, template(:private))

      assert has_element?(view, "#wizard-auth-sso_protected button[disabled]")
      assert has_element?(view, "#wizard-auth-sso_protected", @no_provider)
      refute has_element?(view, "#wizard-auth-public button[disabled]")

      render_click(view, "update_auth", %{"auth" => "sso_protected"})
      assert has_element?(view, "#flash-error", @no_provider)
      assert has_element?(view, "#wizard-auth-private", "Selected")
    end

    test "a template that is on SSO opens on it, with the reason it won't deploy", %{conn: conn} do
      view = wizard(conn, template(:sso_protected))

      assert has_element?(view, "#wizard-auth-sso_protected", "Selected")
      assert has_element?(view, "#wizard-auth-sso_protected", @no_provider)
    end

    test "with a provider it depends on the domain", %{conn: conn} do
      link_authentik()
      view = wizard(conn, template(:private))

      domain(view, "app.example.org")
      assert has_element?(view, "#wizard-auth-sso_protected button[disabled]")

      assert has_element?(
               view,
               "#wizard-auth-sso_protected",
               "Authentik checks apps under example.com, not app.example.org."
             )

      domain(view, "app.example.com")
      view |> element("#wizard-auth-sso_protected button") |> render_click()
      assert has_element?(view, "#wizard-auth-sso_protected", "Selected")
    end

    test "one host of several that it does not cover is enough", %{conn: conn} do
      link_authentik()
      view = wizard(conn, template(:private))

      domain(view, "app.example.com, app.example.org")
      assert has_element?(view, "#wizard-auth-sso_protected button[disabled]")
      assert has_element?(view, "#wizard-auth-sso_protected", "not app.example.org.")
    end

    test "the visual editor refuses it too", %{conn: conn} do
      view = wizard(conn, template(:private))
      domain(view, "app.example.com")
      view |> element("#wizard-next") |> render_click()
      view |> element("#wizard-view-mode button", "Visual") |> render_click()

      select = "#select-gateway-exposure"
      assert has_element?(view, "#{select} [role=option][data-value=sso_protected][disabled]")
      assert has_element?(view, select, @no_provider)

      change = %{"node_id" => "gateway", "key" => "exposure", "value" => "sso_protected"}
      render_click(view, "topology_change", change)
      assert has_element?(view, "#flash-error", @no_provider)

      view |> element("#wizard-view-mode button", "Form") |> render_click()
      view |> element("#wizard-back") |> render_click()
      assert has_element?(view, "#wizard-auth-private", "Selected")
    end
  end

  describe "an app's Settings tab" do
    defp editing(conn, access, domain \\ "app.example.com") do
      app =
        insert(:deployment,
          tenant: insert(:tenant),
          app_template: template(:private),
          domain: domain,
          exposure_mode_override: access
        )

      {:ok, view, _html} = live(conn, ~p"/deployments/#{app.id}?tab=settings")
      view |> element("#settings-edit") |> render_click()
      view
    end

    test "without a provider SSO can't be chosen, and says why", %{conn: conn} do
      view = editing(conn, "private")

      assert has_element?(view, "#settings-auth input[value=sso_protected][disabled]")
      assert has_element?(view, "#settings-auth-sso-refusal", @no_provider)
      refute has_element?(view, "#settings-auth input[value=public][disabled]")
    end

    test "an app that is on SSO keeps its choice in the form", %{conn: conn} do
      view = editing(conn, "sso_protected")

      assert has_element?(
               view,
               "#settings-auth input[value=sso_protected][checked]:not([disabled])"
             )

      assert has_element?(view, "#settings-auth-sso-refusal", @no_provider)
    end

    test "with a provider it can be chosen where that covers the domain", %{conn: conn} do
      link_authentik()

      view = editing(conn, "private")
      refute has_element?(view, "#settings-auth input[value=sso_protected][disabled]")
      refute has_element?(view, "#settings-auth-sso-refusal")

      view = editing(conn, "private", "app.example.org")
      assert has_element?(view, "#settings-auth input[value=sso_protected][disabled]")
      assert has_element?(view, "#settings-auth-sso-refusal", "not app.example.org.")

      view = editing(conn, "public", "auth.example.com")
      assert has_element?(view, "#settings-auth input[value=sso_protected][disabled]")
      assert has_element?(view, "#settings-auth-sso-refusal", "People sign in at this app.")
    end
  end

  describe "the catalog's dialog" do
    defp dialog(conn, template) do
      {:ok, view, _html} = live(conn, ~p"/catalog?template=#{template.id}")
      view
    end

    test "without a provider SSO can't be chosen, and says why", %{conn: conn} do
      view = dialog(conn, template(:private))

      assert has_element?(view, "#deploy-access option[value=sso_protected][disabled]")
      assert has_element?(view, "#deploy-access-sso-refusal", @no_provider)
    end

    test "a template that is on SSO is refused in words when it is deployed", %{conn: conn} do
      space = insert(:tenant)
      template = template(:sso_protected)
      view = dialog(conn, template)

      assert has_element?(
               view,
               "#deploy-access option[value=sso_protected][selected]:not([disabled])"
             )

      render_submit(view, "deploy", %{
        "tenant_id" => to_string(space.id),
        "exposure_mode" => "sso_protected",
        "domain" => "app.example.com"
      })

      assert has_element?(view, "#flash-error", "Deployment failed: #{@no_provider}")
      assert Repo.aggregate(Deployment, :count) == 0
    end

    test "with a provider nothing is said", %{conn: conn} do
      link_authentik()
      view = dialog(conn, template(:private))

      refute has_element?(view, "#deploy-access option[value=sso_protected][disabled]")
      refute has_element?(view, "#deploy-access-sso-refusal")
    end
  end
end
