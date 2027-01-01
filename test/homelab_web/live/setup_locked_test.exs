defmodule HomelabWeb.SetupLockedTest do
  @moduledoc """
  Who may use the setup wizard: anybody before HIAB has an administrator, and from then on
  an administrator, also when setup is run again.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.{Accounts, Repo, Settings, SignInProvider}
  alias Homelab.Accounts.User
  alias Homelab.Auth.BreakGlass
  alias Homelab.Settings.SystemSetting
  alias Homelab.Test.FakeAuthentik
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global

  setup do
    Settings.set("base_domain", "lab.example.com")
    %{fake: FakeAuthentik.start(permissions: FakeAuthentik.every_right())}
  end

  @link %{"address" => "https://auth.example.com", "token" => "hiab-token"}

  defp run_setup_again(_context), do: Settings.delete("setup_completed") && :ok

  defp link!(_context) do
    {:ok, provider} = SignInProvider.link("authentik", @link)
    %{provider: provider}
  end

  defp kept, do: {Repo.all(SystemSetting), Repo.all(User)}

  # The page shown in place of setup, as one to search.
  defp locked(conn) do
    html = conn |> get(~p"/setup") |> html_response(403)
    assert DaisyClasses.find(html) == []
    LazyHTML.from_document(html)
  end

  defp there?(page, selector), do: LazyHTML.query(page, selector) |> Enum.any?()

  describe "setup run again" do
    setup [:link!, :run_setup_again]

    test "shows an administrator the wizard", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3")
      assert has_element?(view, "#setup-unlink-provider")
    end

    test "shows somebody who came in by break-glass the wizard" do
      {:ok, breakglass} = Accounts.get_or_create_breakglass_admin()
      conn = log_in_user(unauthenticated_conn(), breakglass)
      {:ok, view, _html} = live(conn, ~p"/setup?step=3")
      assert has_element?(view, "#setup-unlink-provider")
    end

    test "shows nobody else any of it, and where to sign in" do
      Settings.set("oidc_issuer", "https://login.example.com")
      page = locked(unauthenticated_conn())

      assert there?(page, "#setup-locked-sign-in[href='/auth/oidc']")
      refute there?(page, "#setup-locked-user")
      refute there?(page, "#setup-unlink-provider")
      arm = page |> LazyHTML.query("#setup-locked-arm code") |> LazyHTML.text()
      assert arm == BreakGlass.arm_command()
    end

    test "says to a member who they are signed in as" do
      member = insert(:user, role: :member, name: "Lee Park")
      page = unauthenticated_conn() |> log_in_user(member) |> locked()
      assert page |> LazyHTML.query("#setup-locked-user") |> LazyHTML.text() =~ "Lee Park"
      refute there?(page, "#setup-locked-sign-in")
    end
  end

  describe "a page that was open before there was an administrator" do
    setup context do
      Repo.delete_all(User)
      run_setup_again(context)
      {:ok, view, _html} = live(unauthenticated_conn(), ~p"/setup?step=3")
      link!(context)
      # The settings that saved have reached the page, which asks at each who is there.
      _ = :sys.get_state(view.pid)
      insert(:user, sub: "kim", role: :admin)
      %{view: view}
    end

    for {event, params} <- [
          {"save_step_1",
           %{"step1" => %{"instance_name" => "Theirs", "base_domain" => "evil.example.com"}}},
          {"save_oidc",
           %{
             "oidc" => %{
               "oidc_issuer" => "https://evil.example.com",
               "oidc_client_id" => "a",
               "oidc_client_secret" => "b"
             }
           }},
          {"save_infrastructure", %{}},
          {"create_space", %{"tenant" => %{"name" => "Theirs", "slug" => "theirs"}}},
          {"open_provider_unlink", %{}},
          {"unlink_provider", %{"leave" => "true"}},
          {"install_provider", %{"install" => %{}}},
          {"change_provider_link", %{"provider" => @link}},
          {"check_provider_link", %{}},
          {"link_provider", %{"provider" => @link}},
          {"next", %{}}
        ] do
      test "does nothing more: #{event}", %{view: view, fake: fake} do
        before = {kept(), FakeAuthentik.requests(fake)}

        assert {:error, {:redirect, %{to: "/setup"}}} =
                 render_hook(view, unquote(event), unquote(Macro.escape(params)))

        assert {kept(), FakeAuthentik.requests(fake)} == before
      end
    end

    test "does not turn to another step", %{view: view} do
      assert {:error, {:redirect, %{to: "/setup"}}} = render_patch(view, ~p"/setup?step=5")
      refute Settings.setup_completed?()
    end

    test "closes when a setting is changed", %{view: view} do
      Settings.set("instance_name", "Kim's")
      assert_redirect(view, ~p"/setup")
    end
  end

  test "the sign-in of a provider is not moved by somebody who is not signed in", context do
    link!(context)
    run_setup_again(context)
    before = kept()

    conn = post(unauthenticated_conn(), ~p"/auth/oidc/confirm")
    assert redirected_to(conn) == "/"
    assert get_session(conn, :oidc_confirm_state) == nil

    # Nor is it with an answer of the provider that somebody has all the same.
    conn =
      build_conn()
      |> init_test_session(%{oidc_confirm_state: "s"})
      |> get(~p"/auth/oidc/callback", %{"code" => "c", "state" => "s"})

    assert redirected_to(conn) == "/setup?step=3"
    assert get_session(conn, :user_id) == nil
    assert kept() == before
  end

  test "before there is an administrator, anybody may set HIAB up", context do
    Repo.delete_all(User)
    run_setup_again(context)
    {:ok, view, _html} = live(unauthenticated_conn(), ~p"/setup?step=3")
    assert has_element?(view, "#setup-ways")
  end
end
