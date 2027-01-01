defmodule HomelabWeb.SetupRefusedWriteTest do
  @moduledoc """
  Every write the setup wizard makes either lands or keeps the operator on the step,
  with a flash naming the setting that was refused and why. Nothing a step saves is
  half-saved.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.RefusedSettingWrites
  alias Homelab.Settings

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    original = Application.get_env(:homelab, :orchestrator)
    original_client = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :orchestrator, nil)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Settings.reset_cache()
    Homelab.Config.reset_inferred_orchestrator()

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _ ->
        {:ok, %{"ServerVersion" => "27.3.1", "Swarm" => %{"LocalNodeState" => "inactive"}}}

      "/version", _ ->
        {:ok, %{"Version" => "27.3.1"}}

      _, _ ->
        {:error, {:not_found, %{}}}
    end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, original)
      Application.put_env(:homelab, :docker_client, original_client)
      Homelab.Config.reset_inferred_orchestrator()
      Settings.reset_cache()
    end)

    {:ok, _} = Settings.set("setup_completed", "false")
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  defp assert_refused(view, key) do
    assert has_element?(view, "#flash-error", key)
    assert has_element?(view, "#flash-error", "has already been taken")
  end

  describe "step 1" do
    for key <- ["instance_name", "base_domain"] do
      test "a refused #{key} keeps the wizard on the step and saves neither", %{conn: conn} do
        RefusedSettingWrites.refuse!([unquote(key)])
        {:ok, view, _html} = live(conn, ~p"/setup")

        view
        |> form("#step1-form", %{
          "step1" => %{"instance_name" => "Lab North", "base_domain" => "lab.example.com"}
        })
        |> render_submit()

        assert_refused(view, unquote(key))
        assert has_element?(view, "#step1-form")
        assert Settings.get("instance_name") == nil
        assert Settings.get("base_domain") == nil
      end
    end
  end

  describe "step 3, another OIDC provider" do
    setup do
      bypass = Bypass.open()
      issuer = "http://localhost:#{bypass.port}"

      Bypass.stub(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            "issuer" => issuer,
            "authorization_endpoint" => "#{issuer}/authorize",
            "token_endpoint" => "#{issuer}/token",
            "userinfo_endpoint" => "#{issuer}/userinfo",
            "jwks_uri" => "#{issuer}/jwks",
            "grant_types_supported" => ["authorization_code", "refresh_token"],
            "scopes_supported" => ["openid", "email", "profile"],
            "response_types_supported" => ["code"]
          })
        )
      end)

      {:ok, issuer: issuer}
    end

    for key <- ["oidc_issuer", "oidc_client_id", "oidc_client_secret"] do
      test "a refused #{key} keeps the wizard on the step and saves none of them",
           %{conn: conn, issuer: issuer} do
        RefusedSettingWrites.refuse!([unquote(key)])
        {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

        view
        |> form("#oidc-form", %{"oidc" => %{"oidc_issuer" => issuer}})
        |> render_change()

        render_click(view, "discover_oidc", %{})

        view
        |> form("#oidc-form", %{
          "oidc" => %{
            "oidc_issuer" => issuer,
            "oidc_client_id" => "hiab",
            "oidc_client_secret" => "s3cret"
          }
        })
        |> render_submit()

        assert_refused(view, unquote(key))
        assert has_element?(view, "#oidc-form")
        assert Settings.get("oidc_issuer") == nil
        assert Settings.get("oidc_client_id") == nil
        assert Settings.get("oidc_client_secret") == nil
      end
    end
  end

  describe "step 2" do
    test "a refused gateway keeps the wizard on the step", %{conn: conn} do
      RefusedSettingWrites.refuse!(["gateway"])
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")

      render_click(view, "select_orchestrator", %{"driver" => "docker_engine"})
      render_click(view, "select_gateway", %{"driver" => "traefik"})
      view |> element("#setup-next") |> render_click()

      assert_refused(view, "gateway")
      assert has_element?(view, "#setup-orchestrators")
      assert Settings.get("gateway") == nil
    end
  end

  describe "step 5" do
    test "a refused setup_completed is shown instead of the finished page", %{conn: conn} do
      {:ok, _} = Settings.set("oidc_issuer", "https://id.example.com")
      {:ok, _} = Settings.set("oidc_client_id", "hiab")
      RefusedSettingWrites.refuse!(["setup_completed"])

      {:ok, view, _html} = live(conn, ~p"/setup?step=5")

      assert has_element?(view, "#setup-not-completed", "setup_completed")
      assert has_element?(view, "#setup-not-completed", "has already been taken")
      refute has_element?(view, "#setup-complete")
      refute Settings.setup_completed?()
    end
  end
end
