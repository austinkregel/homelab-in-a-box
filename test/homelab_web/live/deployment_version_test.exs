defmodule HomelabWeb.DeploymentVersionTest do
  @moduledoc """
  The version picker on a deployment's Settings tab — the answer to "I deployed this
  six months ago and there is no way off the version I picked".
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.FakeRegistry
  alias Homelab.Registries.Distribution
  alias Homelab.Repo

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:deploy, fn _spec -> {:ok, "svc_1"} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:error, :not_found} end)

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)
    |> stub(:update_record, fn _zone, _id, _record -> {:ok, %{id: "rec_1"}} end)
    |> stub(:delete_record, fn _zone, _id -> :ok end)

    # Docker Hub, as far as Distribution can tell, is this fake.
    registry =
      FakeRegistry.start(%{"gitlab/gitlab-ce" => %{tags: ["16.11.0", "17.0.0", "17.1.0-rc1"]}})

    previous_client = Application.get_env(:homelab, :registry_client)
    previous_domain = Application.get_env(:homelab, :base_domain)
    Application.put_env(:homelab, :registry_client, Distribution)
    Application.put_env(:homelab, Distribution, docker_hub_url: registry.base_url)
    Application.put_env(:homelab, :base_domain, "test.local")

    on_exit(fn ->
      restore(:registry_client, previous_client)
      restore(Distribution, nil)
      restore(:base_domain, previous_domain)
    end)

    template = insert(:app_template, name: "GitLab", image: "gitlab/gitlab-ce:16.11.0")
    deployment = insert(:deployment, app_template: template, status: :running)

    %{deployment: deployment, template: template, registry: registry}
  end

  # `render_async/2` returns when the tag fetch's task is DOWN, which is the completion
  # itself; its timeout is only how long it waits before raising. The default is ExUnit's
  # assert_receive_timeout, 100ms, and the fetch makes several HTTP round trips to the fake
  # registry, which a loaded machine stretches past that. The test's own timeout is the
  # bound instead, so a fetch that never finishes still fails.
  defp await_tags(view), do: render_async(view, ExUnit.configuration()[:timeout])

  defp restore(key, nil), do: Application.delete_env(:homelab, key)
  defp restore(key, value), do: Application.put_env(:homelab, key, value)

  defp settings_view(conn, deployment) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}")
    render_click(view, "switch_tab", %{"tab" => "settings"})
    view
  end

  # Opening the editor starts the tag fetch. It is waited for, so that no request is
  # still being answered by the fake registry when the test ends: Bypass's end-of-test
  # check crashes its instance when it has to wait for a handler (see
  # `Homelab.HeldRequests`).
  defp open_editor(view) do
    render_click(view, "start_settings_edit", %{})
    await_tags(view)
  end

  describe "showing the running version" do
    test "an unpinned deployment reports it follows the catalog", %{
      conn: conn,
      deployment: deployment
    } do
      html = settings_view(conn, deployment) |> render()

      assert html =~ "gitlab/gitlab-ce:16.11.0"
      assert html =~ "Catalog default"
    end

    test "a pinned deployment says so, and shows what it diverged from", %{
      conn: conn,
      deployment: deployment
    } do
      {:ok, pinned} =
        Deployments.update_deployment(deployment, %{image_override: "gitlab/gitlab-ce:17.0.0"})

      html = settings_view(conn, pinned) |> render()

      assert html =~ "gitlab/gitlab-ce:17.0.0"
      assert html =~ "Pinned"
      # The catalog default stays visible, so "what am I diverged from" is answerable.
      assert html =~ "gitlab/gitlab-ce:16.11.0"
    end
  end

  describe "changing the version" do
    test "saving a new reference pins the deployment and recreates it", %{
      conn: conn,
      deployment: deployment
    } do
      view = settings_view(conn, deployment)
      open_editor(view)

      html =
        render_submit(view, "save_settings", %{
          "settings" => %{"image" => "gitlab/gitlab-ce:17.0.0"}
        })

      assert html =~ "Settings saved"
      assert Repo.reload!(deployment).image_override == "gitlab/gitlab-ce:17.0.0"
    end

    test "the shared template is untouched, so no sibling moves version", %{
      conn: conn,
      deployment: deployment,
      template: template
    } do
      # The entire reason the override lives on the deployment.
      other_tenant = insert(:tenant)
      sibling = insert(:deployment, app_template: template, tenant: other_tenant)

      view = settings_view(conn, deployment)
      open_editor(view)

      render_submit(view, "save_settings", %{
        "settings" => %{"image" => "gitlab/gitlab-ce:17.0.0"}
      })

      assert Repo.reload!(template).image == "gitlab/gitlab-ce:16.11.0"
      assert Repo.reload!(sibling).image_override == nil
    end

    test "typing the catalog's own image back in means follow, not pin", %{
      conn: conn,
      deployment: deployment
    } do
      {:ok, pinned} =
        Deployments.update_deployment(deployment, %{image_override: "gitlab/gitlab-ce:17.0.0"})

      view = settings_view(conn, pinned)
      open_editor(view)

      render_submit(view, "save_settings", %{
        "settings" => %{"image" => "gitlab/gitlab-ce:16.11.0"}
      })

      assert Repo.reload!(deployment).image_override == nil
    end

    test "clearing the field returns the deployment to the catalog default", %{
      conn: conn,
      deployment: deployment
    } do
      {:ok, pinned} =
        Deployments.update_deployment(deployment, %{image_override: "gitlab/gitlab-ce:17.0.0"})

      view = settings_view(conn, pinned)
      open_editor(view)

      render_submit(view, "save_settings", %{"settings" => %{"image" => ""}})

      assert Repo.reload!(deployment).image_override == nil
    end

    test "a malformed reference is refused rather than sent to the daemon", %{
      conn: conn,
      deployment: deployment
    } do
      view = settings_view(conn, deployment)
      open_editor(view)

      html =
        render_submit(view, "save_settings", %{"settings" => %{"image" => "not a valid ref"}})

      assert html =~ "is not a valid image reference"
      assert Repo.reload!(deployment).image_override == nil
    end

    test "the operator is warned before committing", %{conn: conn, deployment: deployment} do
      view = settings_view(conn, deployment)
      open_editor(view)

      html =
        render_change(view, "settings_changed", %{
          "settings" => %{"image" => "gitlab/gitlab-ce:17.0.0"}
        })

      assert html =~ "recreates the container"
      # The GitLab case: the expensive mistake is not recoverable from this screen.
      assert html =~ "one version at a time"
    end
  end

  describe "tag discovery" do
    test "offers the registry's tags, and picking one fills the field", %{
      conn: conn,
      deployment: deployment
    } do
      view = settings_view(conn, deployment)
      render_click(view, "start_settings_edit", %{})

      # The fetch is async; wait for it to land.
      assert await_tags(view) =~ "17.0.0"

      html = render_click(view, "settings_select_tag", %{"tag" => "17.0.0"})
      assert html =~ "gitlab/gitlab-ce:17.0.0"

      # Picking a tag fills the field; it does not save on its own.
      assert Repo.reload!(deployment).image_override == nil
    end

    test "prereleases are hidden until asked for, and the switch says which", %{
      conn: conn,
      deployment: deployment
    } do
      view = settings_view(conn, deployment)
      render_click(view, "start_settings_edit", %{})
      await_tags(view)

      toggle = "#settings-prereleases-toggle"
      assert has_element?(view, "#{toggle}[aria-checked=false][aria-label='Include prereleases']")
      assert has_element?(view, "[phx-value-tag='17.0.0']")
      refute has_element?(view, "[phx-value-tag='17.1.0-rc1']")

      view |> element(toggle) |> render_click()
      await_tags(view)

      assert has_element?(view, "#{toggle}[aria-checked=true][aria-label='Include prereleases']")
      assert has_element?(view, "[phx-value-tag='17.1.0-rc1']")
    end

    test "a registry that will not answer degrades to the text field", %{
      conn: conn,
      deployment: deployment,
      registry: registry
    } do
      Bypass.down(registry.bypass)

      view = settings_view(conn, deployment)
      render_click(view, "start_settings_edit", %{})

      html = await_tags(view)
      assert html =~ "registry did not answer"
      # The control that always works is still there.
      assert html =~ "settings[image]"
    end
  end

  describe "the overview no longer dead-ends" do
    test "the image links to where it can be changed", %{conn: conn, deployment: deployment} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}")

      assert has_element?(view, "#overview-image", "gitlab/gitlab-ce:16.11.0")
      view |> element("#overview-change-image") |> render_click()
      assert_patched(view, ~p"/deployments/#{deployment.id}?tab=settings")
    end
  end
end
