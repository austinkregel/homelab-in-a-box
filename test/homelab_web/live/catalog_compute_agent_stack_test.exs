defmodule HomelabWeb.CatalogComputeAgentStackTest do
  @moduledoc "compute-agent-server's row in the catalog, and the dialog that installs it."
  use HomelabWeb.ConnCase, async: false

  @moduletag :capture_log

  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.{Deployments, StackDaemon}
  alias Homelab.Deployments.Releases
  alias Homelab.Mocks.Orchestrator
  alias HomelabWeb.DaisyClasses

  @answers %{
    "space" => "new",
    "domain" => "fleet.example.test",
    "oidc_issuer" => "https://login.example.test",
    "oidc_client_id" => "7",
    "oidc_client_secret" => "from-the-provider",
    "admin_permission" => "delete",
    "agent_token" => ""
  }

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Orchestrator, :list_services, fn -> {:ok, []} end)
    stub(Orchestrator, :list_volumes, fn -> {:ok, []} end)
    StackDaemon.put_env(:application_catalogs, [])
    StackDaemon.start()
  end

  defp open_dialog(conn) do
    {:ok, view, _html} = live(conn, ~p"/catalog?install=compute-agent")
    assert has_element?(view, "#install-compute-agent-dialog")
    view
  end

  defp submit(view, attrs \\ %{}) do
    view
    |> element("#install-compute-agent-form")
    |> render_submit(%{"stack" => Map.merge(@answers, attrs)})
  end

  test "is in the Curated list, and opens the dialog", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/catalog")
    view |> element("#catalog-tab-curated") |> render_click()
    assert has_element?(view, "#catalog-stacks #catalog-stack-compute-agent", "1 app · 1 port")

    view |> element("#catalog-stack-compute-agent") |> render_click()
    assert has_element?(view, "#install-compute-agent-dialog")
    refute has_element?(view, "#install-pluteus-dialog")

    view |> element("#install-compute-agent-cancel") |> render_click()
    refute has_element?(view, "#install-compute-agent-dialog")
  end

  test "suggests an address, shows what to allow, and hides what is secret", %{conn: conn} do
    view = open_dialog(conn)

    assert has_element?(
             view,
             "#install-compute-agent-domain[value='compute-agent.homelab.local']"
           )

    assert has_element?(
             view,
             "#install-compute-agent-addresses " <>
               "button[data-copy-text='https://compute-agent.homelab.local/auth/callback']"
           )

    assert has_element?(view, "#install-compute-agent-addresses", "Allow this address")
    assert has_element?(view, "#install-compute-agent-client-secret[type=password]")
    assert has_element?(view, "#install-compute-agent-agent-token[type=password]")
    assert DaisyClasses.find(render(view)) == []
  end

  test "installs with the answers and goes to its release", %{conn: conn} do
    view = open_dialog(conn)
    submit(view)

    {path, flash} = assert_redirect(view, 10_000)
    assert flash["info"] =~ "AUTH_TOKEN"

    assert [app] = Deployments.list_deployments()
    assert path == "/deployments/#{app.id}?tab=releases"
    assert app.env_overrides["OIDC_ADMIN_PERMISSION"] == "delete"
    assert Releases.decrypted_secrets(app.id)["OIDC_CLIENT_SECRET"] == "from-the-provider"

    {:ok, view, _html} = live(conn, ~p"/deployments/#{app.id}?tab=environment")
    assert render(view) =~ "AUTH_TOKEN"
    refute render(view) =~ app.env_overrides["AUTH_TOKEN"]

    {:ok, view, _html} = live(conn, ~p"/catalog?install=compute-agent")
    assert has_element?(view, "#catalog-stack-compute-agent", "Installed in Compute agent")
  end

  test "an answer that is refused stays in the form", %{conn: conn} do
    view = open_dialog(conn)
    submit(view, %{"admin_permission" => ""})
    assert render_async(view, 5_000) =~ "can&#39;t be blank"
    assert has_element?(view, "#install-compute-agent-submit:not([disabled])")
    assert Deployments.list_deployments() == []
  end

  test "that fails says why", %{conn: conn} do
    volume = "homelab-compute-agent-compute-agent-server-app-data"
    stub(Orchestrator, :list_volumes, fn -> {:ok, [%{name: volume}]} end)

    view = open_dialog(conn)
    submit(view)
    _ = render_async(view, 5_000)
    assert has_element?(view, "#install-compute-agent-error", volume)
    assert Deployments.list_deployments() == []
  end
end
