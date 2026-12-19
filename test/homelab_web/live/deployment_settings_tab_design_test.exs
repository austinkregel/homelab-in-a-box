defmodule HomelabWeb.DeploymentSettingsTabDesignTest do
  @moduledoc """
  The Settings tab built from the design system: settings groups of rows in a fixed
  order, the ports and routes in table wells, one save bar, the review dialog, and the
  read view and the editor drawn from the same rows.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.SettingsForm
  alias HomelabWeb.DeploymentSettings

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:deploy, fn _spec -> {:ok, "svc_1"} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:publish, fn _, _ -> :ok end)
    |> stub(:unpublish, fn _, _ -> :ok end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:error, :not_found} end)

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)
    |> stub(:update_record, fn _zone, _id, _record -> {:ok, %{id: "rec_1"}} end)
    |> stub(:delete_record, fn _zone, _id -> :ok end)

    git =
      insert(:deployment,
        tenant: insert(:tenant),
        app_template:
          insert(:app_template,
            name: "Forgejo",
            slug: "forgejo",
            image: "forgejo/forgejo:8",
            ports: [
              %{"internal" => 3000, "role" => "web"},
              %{"internal" => 22, "role" => "other"}
            ],
            exposure_mode: :public
          ),
        domain: "git.example.com",
        routed_port: 3000,
        ports_override: [
          %{"internal" => "3000", "role" => "web", "protocol" => "tcp"},
          %{
            "internal" => "22",
            "external" => "2222",
            "role" => "other",
            "protocol" => "tcp",
            "published" => true
          }
        ],
        resource_limits_override: %{"memory_mb" => 256, "cpu_shares" => 512},
        status: :running,
        external_id: "forgejo-1"
      )

    %{git: git}
  end

  defp open(conn, deployment) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}")
    render_click(view, "switch_tab", %{"tab" => "settings"})
    view
  end

  defp editing(conn, deployment) do
    view = open(conn, deployment)
    view |> element("#settings-edit") |> render_click()
    view
  end

  defp ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end

  # The component on its own, for the registry states the LiveView only reaches through a
  # live registry.
  defp render_settings(deployment, overrides) do
    form = SettingsForm.from_deployment(deployment)

    assigns =
      Map.merge(
        %{
          admin?: true,
          form: form,
          base: form,
          deployment: deployment,
          editing: true,
          available_tags: :idle,
          show_prereleases: false
        },
        overrides
      )

    (&DeploymentSettings.settings_tab/1)
    |> render_component(assigns)
    |> LazyHTML.from_fragment()
  end

  defp present?(doc, selector), do: LazyHTML.query(doc, selector) |> Enum.count() > 0

  describe "the read view" do
    test "opens with the page header, the running image and the edit action", %{
      conn: conn,
      git: git
    } do
      view = open(conn, git)

      assert has_element?(view, "#settings-header h1", "Settings")
      assert has_element?(view, "#settings-header .hl-header-facts .hl-mono", "forgejo/forgejo:8")
      assert has_element?(view, "#settings-header #settings-edit", "Edit configuration")
    end

    test "lays the groups out in the board's order, Danger last", %{conn: conn, git: git} do
      view = open(conn, git)

      assert ids(view, "#settings-tab section.hl-group") == [
               "settings-group-version",
               "settings-group-network",
               "settings-group-runtime",
               "settings-group-resources",
               "settings-group-health",
               "settings-group-danger"
             ]

      assert has_element?(view, "#settings-group-danger.hl-group-danger")
    end

    test "shows each value where the editor puts its control", %{conn: conn, git: git} do
      view = open(conn, git)

      assert has_element?(view, "#settings-image-value", "forgejo/forgejo:8")
      assert has_element?(view, "#settings-image-catalog", "Catalog default")
      assert has_element?(view, "#settings-namespace-value", "Its own network")
      assert has_element?(view, "#settings-auth-value", "None")
      assert has_element?(view, "#settings-memory-value", "256")
      assert has_element?(view, "#settings-cpu-value", "512")
      refute has_element?(view, "#settings-kernel-panel")
      assert has_element?(view, "#settings-row-kernel .hl-setting-note", "None set")

      refute has_element?(view, "#settings-image")
      refute has_element?(view, "#settings-namespace")
      refute has_element?(view, "#settings-savebar")
    end

    test "puts the ports and routes in table wells inside the Network group", %{
      conn: conn,
      git: git
    } do
      view = open(conn, git)

      assert has_element?(view, "#settings-group-network .hl-table-well tbody#settings-ports")
      assert has_element?(view, "#settings-port-0", "3000")
      assert has_element?(view, "#settings-port-0", "git.example.com/")
      assert has_element?(view, "#settings-port-1", "Published on host")
      assert has_element?(view, "#settings-port-1", "0.0.0.0:2222")

      assert has_element?(view, "#settings-group-network .hl-table-well tbody#settings-routes")
      assert has_element?(view, "#settings-route-0", "git.example.com")
      assert has_element?(view, "#settings-route-0", "Primary")
      # Read only: nothing to remove.
      refute has_element?(view, "#settings-ports button[phx-click=settings_remove_port]")
    end

    test "the routes table's last column has no header", %{conn: conn, git: git} do
      view = open(conn, git)

      headers =
        view
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("#settings-group-network .hl-table-well:has(#settings-routes) th")
        |> Enum.map(&LazyHTML.text/1)
        |> Enum.map(&String.trim/1)

      assert headers == ["Host", "Path", "To port", ""]
    end

    test "states how the app is reached", %{conn: conn, git: git} do
      view = open(conn, git)

      assert has_element?(view, "#settings-reach-exposure", "Reverse proxy")
      assert has_element?(view, "#settings-reach .hl-setting-note", "https://git.example.com")
      assert has_element?(view, "#settings-reach .hl-setting-note", "0.0.0.0:2222")
    end

    test "kernel privileges that are set are listed without opening the editor", %{
      conn: conn,
      git: git
    } do
      {:ok, privileged} =
        Deployments.update_deployment(git, %{capabilities_add_override: ["NET_ADMIN"]})

      view = open(conn, privileged)

      assert has_element?(view, "#settings-row-kernel .hl-setting-note", "NET_ADMIN added")
      assert has_element?(view, "#settings-caps-add .hl-tag.hl-warning", "NET_ADMIN")
      refute has_element?(view, "#settings-kernel-toggle")
    end
  end

  describe "the editor" do
    test "draws the same rows with their controls, and no save bar until a change", %{
      conn: conn,
      git: git
    } do
      view = editing(conn, git)

      refute has_element?(view, "#settings-edit")
      assert has_element?(view, "#settings-row-image #settings-image")
      assert has_element?(view, "#settings-row-namespace #settings-namespace")
      assert has_element?(view, "#settings-row-restart #settings-restart")
      assert has_element?(view, "#settings-row-memory #settings-memory")
      assert has_element?(view, "#settings-add-port")
      assert has_element?(view, "#settings-add-route")
      assert has_element?(view, "#settings-kernel-toggle")
      assert has_element?(view, "#settings-kernel-panel.hidden")
      refute has_element?(view, "#settings-savebar")
    end

    test "choices post with the form and mark the selected one", %{conn: conn, git: git} do
      view = editing(conn, git)

      assert has_element?(
               view,
               ~s(#settings-auth label.hl-primary input[name="settings[auth]"][value=public][checked])
             )

      render_change(view, "settings_changed", %{"settings" => %{"auth" => "private"}})

      assert has_element?(
               view,
               ~s(#settings-auth label.hl-primary input[name="settings[auth]"][value=private][checked])
             )
    end

    test "sticky sessions is a switch that posts with the form", %{conn: conn, git: git} do
      view = editing(conn, git)

      assert has_element?(view, "#settings-sticky[type=checkbox][role=switch]:not([checked])")

      render_change(view, "settings_changed", %{"settings" => %{"sticky" => "true"}})

      assert has_element?(view, "#settings-sticky[checked]")
      assert has_element?(view, "#settings-savebar", "Sticky sessions")
    end

    test "a changed limit notes what it was", %{conn: conn, git: git} do
      view = editing(conn, git)

      render_change(view, "settings_changed", %{"settings" => %{"cpu_shares" => "1024"}})

      assert has_element?(view, "#settings-row-cpu .hl-setting-note", "Was 512")
      refute has_element?(view, "#settings-row-memory .hl-setting-note")
    end

    test "one save bar names the changes; Discard clears it", %{conn: conn, git: git} do
      view = editing(conn, git)

      render_change(view, "settings_changed", %{"settings" => %{"memory_mb" => "2048"}})

      assert has_element?(view, "#settings-savebar", "1 unsaved change")
      assert has_element?(view, "#settings-savebar", "Memory (MB)")
      assert has_element?(view, "#settings-savebar #settings-discard")
      assert has_element?(view, "#settings-savebar #settings-review-open")
      # The bar is the only save control on the page.
      refute has_element?(view, "#settings-form button[type=submit]")

      view |> element("#settings-discard") |> render_click()

      refute has_element?(view, "#settings-savebar")
    end

    test "Review opens the dialog with each change, and Cancel closes it", %{
      conn: conn,
      git: git
    } do
      view = editing(conn, git)

      render_change(view, "settings_changed", %{"settings" => %{"memory_mb" => "2048"}})
      view |> element("#settings-review-open") |> render_click()

      assert has_element?(view, "#settings-review [role=dialog]")
      assert has_element?(view, "#settings-review-title", "Recreate Forgejo?")
      assert has_element?(view, "#settings-review-rows", "Memory (MB)")
      assert has_element?(view, "#settings-review-rows", "2048")

      view |> element("#settings-review-cancel") |> render_click()

      refute has_element?(view, "#settings-review")
      assert has_element?(view, "#settings-savebar")
    end

    test "Recreate now saves what the editor holds", %{conn: conn, git: git} do
      view = editing(conn, git)

      render_change(view, "settings_changed", %{"settings" => %{"memory_mb" => "2048"}})
      view |> element("#settings-review-open") |> render_click()
      view |> element("#settings-review-confirm") |> render_click()

      assert Homelab.Repo.reload!(git).resource_limits_override["memory_mb"] == 2048
      refute has_element?(view, "#settings-review")
      assert has_element?(view, "#settings-edit")
    end

    test "changing the image warns before committing", %{conn: conn, git: git} do
      view = editing(conn, git)

      refute has_element?(view, "#settings-image-warning")

      render_change(view, "settings_changed", %{"settings" => %{"image" => "forgejo/forgejo:9"}})

      assert has_element?(view, "#settings-image-warning", "one version at a time")
      assert has_element?(view, "#settings-image-pinned", "forgejo/forgejo:8")
    end

    test "kernel privileges that are set open with the editor", %{conn: conn, git: git} do
      {:ok, privileged} =
        Deployments.update_deployment(git, %{capabilities_add_override: ["NET_ADMIN"]})

      view = editing(conn, privileged)

      assert has_element?(view, "#settings-kernel-panel")
      refute has_element?(view, "#settings-kernel-panel.hidden")
    end
  end

  describe "the Danger group" do
    test "deletes the app through the page's delete action", %{conn: conn, git: git} do
      view = open(conn, git)

      assert has_element?(view, "#settings-row-delete", "Delete Forgejo")

      assert {:error, {:live_redirect, %{to: "/"}}} =
               view |> element("#settings-delete") |> render_click()

      assert Homelab.Repo.get(Homelab.Deployments.Deployment, git.id) == nil
    end
  end

  describe "the version picker's registry states" do
    test "idle: an image the registry cannot be asked about shows no picker", %{git: git} do
      doc = render_settings(git, %{available_tags: :idle})

      refute present?(doc, "#settings-available-versions")
      refute present?(doc, "#settings-prereleases-toggle")
    end

    test "loading: says it is asking, with the prerelease switch", %{git: git} do
      doc = render_settings(git, %{available_tags: :loading})

      assert present?(doc, "#settings-available-versions #settings-tags-loading")
      assert present?(doc, "#settings-prereleases-toggle[aria-checked=false]")
    end

    test "answered: one button per tag, the running one pressed", %{git: git} do
      tags = [%{tag: "9"}, %{tag: "8"}]
      doc = render_settings(git, %{available_tags: {:ok, tags}, show_prereleases: true})

      assert present?(doc, "#settings-tag-9[aria-pressed=false][phx-click=settings_select_tag]")
      assert present?(doc, "#settings-tag-8.hl-primary[aria-pressed=true]")
      assert present?(doc, "#settings-prereleases-toggle[aria-checked=true]")
    end

    test "answered: the tags take the group's width, not the 300px control column", %{git: git} do
      tags = for n <- 1..50, do: %{tag: "1.#{n}.0"}
      doc = render_settings(git, %{available_tags: {:ok, tags}})

      list = LazyHTML.query(doc, "#settings-group-version > #settings-tags.hl-row")
      assert list |> LazyHTML.query("[phx-click=settings_select_tag]") |> Enum.count() == 50
      refute present?(doc, ".hl-setting-control [phx-click=settings_select_tag]")
    end

    test "a setting's row stays on one line only when it holds an input" do
      css = File.read!("assets/css/hiab.css")

      selectors =
        for [_, selector] <- Regex.scan(~r/^([^{}\n]+)\{[^}]*flex-wrap:nowrap/m, css),
            selector =~ ".hl-setting-control",
            do: selector

      assert selectors == [".hl-setting-control .hl-row:has(>.hl-input)"]
    end

    test "answered with nothing: says so", %{git: git} do
      doc = render_settings(git, %{available_tags: {:ok, []}})

      assert present?(doc, "#settings-tags-empty")
    end

    test "error: the image field stays, and the switch goes", %{git: git} do
      doc = render_settings(git, %{available_tags: {:error, :timeout}})

      assert present?(doc, "#settings-tags-error")
      assert present?(doc, "#settings-image")
      refute present?(doc, "#settings-prereleases-toggle")
    end
  end
end
