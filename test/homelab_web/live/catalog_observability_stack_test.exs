defmodule HomelabWeb.CatalogObservabilityStackTest do
  @moduledoc "The observability stack's row in the catalog, and the dialog that installs it."
  use HomelabWeb.ConnCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Mocks.DockerClient
  alias Homelab.Observability.{StackRoles, Stacks}
  alias Homelab.StackDaemon
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, []} end)
    StackDaemon.put_env(:application_catalogs, [])
    StackDaemon.start()
  end

  defp open_dialog(conn) do
    {:ok, view, _html} = live(conn, ~p"/catalog?install=observability")
    assert has_element?(view, "#install-stack-dialog")
    view
  end

  defp submit(view, attrs \\ %{}),
    do: view |> form("#install-stack-form", stack: attrs) |> render_submit()

  describe "the row" do
    test "is in the Curated list without any catalog source, and opens the dialog", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/catalog")
      refute has_element?(view, "#catalog-stack-observability")

      view |> element("#catalog-tab-curated") |> render_click()
      assert has_element?(view, "#catalog-stacks", "2 stacks")
      assert has_element?(view, "#catalog-stack-observability", "10 apps · 1 port")
      refute has_element?(view, "#install-stack-dialog")

      view |> element("#catalog-stack-observability") |> render_click()
      assert has_element?(view, "#install-stack-dialog")

      view |> element("#install-stack-cancel") |> render_click()
      refute has_element?(view, "#install-stack-dialog")
    end

    test "links to the settings once there is a stack, and the dialog does not open",
         %{conn: conn} do
      StackDaemon.stack!()
      {:ok, view, _html} = live(conn, ~p"/catalog?install=observability")

      assert has_element?(
               view,
               "a#catalog-stack-observability[href='/settings?section=observability']",
               "Installed in Observability"
             )

      refute has_element?(view, "#install-stack-dialog")
    end
  end

  describe "the dialog" do
    test "suggests a new space, Grafana's address and 30 days, and names the apps",
         %{conn: conn} do
      view = open_dialog(conn)

      assert has_element?(view, "#catalog-tab-curated[aria-selected=true]")
      assert has_element?(view, "#install-stack-space option[selected]", "New space")
      assert has_element?(view, "#install-stack-grafana[value='grafana.homelab.local']")
      assert has_element?(view, "#install-stack-retention option[selected]", "30 days")
      refute has_element?(view, "#install-stack-logs")

      for role <- StackRoles.all(),
          do: assert(has_element?(view, "#install-stack-apps", StackRoles.template(role).name))

      assert DaisyClasses.find(render(view)) == []
    end

    test "says how many running apps have to be deployed again", %{conn: conn} do
      insert(:deployment, status: :running)
      insert(:deployment, status: :stopped)
      assert has_element?(open_dialog(conn), "#install-stack-logs", "1 app is running now")

      insert(:deployment, status: :running)
      assert has_element?(open_dialog(conn), "#install-stack-logs", "2 apps are running now")
    end

    test "says what is wrong with an answer as it is typed", %{conn: conn} do
      view = open_dialog(conn)

      html =
        view
        |> form("#install-stack-form", stack: %{grafana_domain: "grafana"})
        |> render_change()

      assert html =~ "is not a valid hostname"
    end
  end

  describe "installing" do
    test "creates the stack and goes to its release", %{conn: conn, user: user} do
      media = insert(:tenant, name: "Media", slug: "media")
      view = open_dialog(conn)

      html =
        submit(view, %{
          space: media.id,
          grafana_domain: "graphs.example.test",
          retention_days: 90
        })

      assert html =~ "Installing…"
      {path, flash} = assert_redirect(view, 10_000)

      stack = Stacks.get()
      grafana = Enum.find(stack.members, &(&1.role == :dashboards)).deployment
      assert path == "/deployments/#{grafana.id}?tab=releases"
      assert flash["info"] =~ "Installing the observability stack in Media"

      assert {stack.tenant_id, stack.retention_days, stack.linked_by_id} ==
               {media.id, 90, user.id}

      assert grafana.domain == "graphs.example.test"
    end

    test "an answer that is refused stays in the form", %{conn: conn} do
      view = open_dialog(conn)
      submit(view, %{grafana_domain: "grafana"})

      assert render_async(view) =~ "is not a valid hostname"
      assert has_element?(view, "#install-stack-submit:not([disabled])", "Install stack")
      assert Stacks.get() == nil
    end

    test "that fails says why and can be tried again", %{conn: conn} do
      stub(DockerClient, :get, fn _, _ -> {:error, {:connection_error, :econnrefused}} end)
      view = open_dialog(conn)
      submit(view)
      _ = render_async(view)

      assert has_element?(view, "#install-stack-error", "Docker does not answer")
      assert has_element?(view, "#install-stack-submit:not([disabled])")
      assert Stacks.get() == nil
    end

    test "cannot be cancelled or started twice, and finishes when the page is closed",
         %{conn: conn} do
      test_pid = self()

      stub(DockerClient, :upload_archive, fn _, _, _ ->
        send(test_pid, {:writing, self()})

        receive do
          :go -> :ok
        end
      end)

      view = open_dialog(conn)
      submit(view)
      assert_receive {:writing, installer}, 5_000

      render_click(view, "close_stack_install")
      render_submit(view, "install_stack", %{"stack" => %{}})
      assert has_element?(view, "#install-stack-submit[disabled]", "Installing…")

      installed = Process.monitor(installer)
      page = Process.monitor(view.pid)
      Process.flag(:trap_exit, true)
      GenServer.stop(view.pid, :shutdown)
      assert_receive {:DOWN, ^page, _, _, _}, 5_000

      stub(DockerClient, :upload_archive, fn _, _, _ -> :ok end)
      send(installer, :go)
      assert_receive {:DOWN, ^installed, _, _, :normal}, 10_000

      assert %{members: members} = Stacks.get()
      assert length(members) == 10

      assert [_release] =
               Homelab.Repo.all(Homelab.Deployments.Release)
    end
  end
end
