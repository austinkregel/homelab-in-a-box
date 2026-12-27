defmodule HomelabWeb.CatalogPluteusStackTest do
  @moduledoc "Pluteus's row in the catalog, and the dialog that installs it."
  use HomelabWeb.ConnCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.{Deployments, StackDaemon}
  alias Homelab.Deployments.{FailedInstall, Releases}
  alias Homelab.Mocks.Orchestrator
  alias HomelabWeb.DaisyClasses

  @answers %{
    "space" => "new",
    "domain" => "media.example.test",
    "oidc_issuer" => "https://login.example.test",
    "oidc_client_id" => "pluteus",
    "oidc_client_secret" => "from-the-provider"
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
    {:ok, view, _html} = live(conn, ~p"/catalog?install=pluteus")
    assert has_element?(view, "#install-pluteus-dialog")
    view
  end

  # The form's params as the browser sends them, with the buttons that add and remove a folder.
  defp change(view, attrs), do: send_form(view, attrs, &render_change/2)
  defp submit(view, attrs \\ %{}), do: send_form(view, attrs, &render_submit/2)

  defp send_form(view, attrs, send) do
    view |> element("#install-pluteus-form") |> send.(%{"stack" => Map.merge(@answers, attrs)})
  end

  test "is in the Curated list, and opens the dialog", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/catalog")
    view |> element("#catalog-tab-curated") |> render_click()
    assert has_element?(view, "#catalog-stacks #catalog-stack-pluteus", "4 apps · 1 port")

    view |> element("#catalog-stack-pluteus") |> render_click()
    assert has_element?(view, "#install-pluteus-dialog")
    refute has_element?(view, "#install-stack-dialog")

    view |> element("#install-pluteus-cancel") |> render_click()
    refute has_element?(view, "#install-pluteus-dialog")
  end

  test "suggests an address and aut.hair, and has the design system's classes only",
       %{conn: conn} do
    view = open_dialog(conn)
    assert has_element?(view, "#install-pluteus-space option[selected]", "New space")
    assert has_element?(view, "#install-pluteus-domain[value='pluteus.homelab.local']")
    assert has_element?(view, "#install-pluteus-issuer[value='https://aut.hair']")
    assert has_element?(view, "#install-pluteus-client-secret[type=password]")
    refute has_element?(view, "#install-pluteus-folder-0")
    assert DaisyClasses.find(render(view)) == []
  end

  test "the addresses to allow follow the domain", %{conn: conn} do
    view = open_dialog(conn)
    copy = "#install-pluteus-addresses button[data-copy-text='https://"
    assert has_element?(view, copy <> "pluteus.homelab.local/auth/callback']")

    change(view, %{"domain" => "media.example.test"})
    assert has_element?(view, copy <> "media.example.test/auth/callback']")
    assert has_element?(view, copy <> "media.example.test/auth/signed-out']")

    change(view, %{"domain" => "media"})
    refute has_element?(view, "#install-pluteus-addresses")
  end

  test "folders are added and removed", %{conn: conn} do
    view = open_dialog(conn)
    assert has_element?(view, "#install-pluteus-folder-add[name='stack[folders_sort][]']")

    change(view, %{"folders_sort" => ["new"]})
    assert has_element?(view, "#install-pluteus-folder-0 input[type=number][value='180']")

    folders = %{
      "0" => %{"name" => "music", "host_path" => "/srv/music", "days" => "180"},
      "1" => %{"name" => "films", "host_path" => "/srv/films", "days" => "30"}
    }

    change(view, %{"folders" => folders, "folders_sort" => ["0", "1"], "folders_drop" => [""]})
    assert has_element?(view, "#install-pluteus-folder-1 input[value='/srv/films']")

    change(view, %{
      "folders" => folders,
      "folders_sort" => ["0", "1"],
      "folders_drop" => ["", "0"]
    })

    assert has_element?(view, "#install-pluteus-folder-0 input[value='/srv/films']")
    refute has_element?(view, "#install-pluteus-folder-1")
  end

  test "installs with the answers and goes to its release", %{conn: conn} do
    view = open_dialog(conn)

    submit(view, %{
      "folders" => %{"0" => %{"name" => "music", "host_path" => "/srv/music", "days" => "90"}}
    })

    {path, flash} = assert_redirect(view, 10_000)
    assert flash["info"] =~ "Installing Pluteus in Pluteus"
    assert flash["info"] =~ "No Administrator exists"

    app = Enum.find(Deployments.list_deployments(), & &1.domain)
    assert path == "/deployments/#{app.id}?tab=releases"
    assert app.env_overrides["LIBRARY_ROOTS"] == "music:/library/music:90"
    assert Releases.decrypted_secrets(app.id)["OIDC_CLIENT_SECRET"] == "from-the-provider"

    {:ok, view, _html} = live(conn, ~p"/catalog?install=pluteus")
    assert has_element?(view, "#catalog-stack-pluteus", "Installed in Pluteus")
    assert has_element?(view, "#install-pluteus-space option", "New space: Pluteus 2")
  end

  test "an answer that is refused stays in the form", %{conn: conn} do
    view = open_dialog(conn)
    submit(view, %{"oidc_client_secret" => ""})
    assert render_async(view, 5_000) =~ "can&#39;t be blank"
    assert has_element?(view, "#install-pluteus-submit:not([disabled])")
    assert Deployments.list_deployments() == []
  end

  test "that fails says why and can be tried again", %{conn: conn} do
    insert(:tenant, name: "Media", slug: "media")
    volume = "homelab-pluteus-pluteus-db-var-lib-postgresql-data"
    stub(Orchestrator, :list_volumes, fn -> {:ok, [%{name: volume}]} end)

    view = open_dialog(conn)
    submit(view)
    _ = render_async(view, 5_000)

    assert has_element?(view, "#install-pluteus-error", volume)
    assert has_element?(view, "#install-pluteus-submit:not([disabled])")
    assert Deployments.list_deployments() == []
  end

  test "an app's page leaves for the catalog when its install is undone", %{conn: conn} do
    deployment = insert(:deployment)
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}")
    Homelab.Repo.delete!(deployment)

    send(view.pid, {:release_updated, deployment.id})
    FailedInstall.announce([deployment.id], "Pluteus was not installed")

    assert {"/catalog", %{"error" => "Pluteus was not installed"}} = assert_redirect(view, 5_000)
  end
end
