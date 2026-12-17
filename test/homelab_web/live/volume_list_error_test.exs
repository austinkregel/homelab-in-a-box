defmodule HomelabWeb.VolumeListErrorTest do
  @moduledoc """
  When the daemon cannot list its volumes, every page that reads that list says so, and
  nothing decides from it whether a mount borrows another app's data.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Storage

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:deploy, fn _spec -> {:ok, "recreated_container"} end)
    |> stub(:list_volumes, fn -> {:ok, [%{name: "music-library", labels: %{}}]} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)

    :ok
  end

  defp daemon_refuses do
    stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:error, :econnrefused} end)
  end

  describe "Storage.volume_names/0" do
    test "returns the names the daemon lists, sorted" do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn ->
        {:ok, [%{name: "b-vol"}, %{"name" => "a-vol"}, %{name: ""}]}
      end)

      assert Storage.volume_names() == {:ok, ["a-vol", "b-vol"]}
    end

    test "returns the daemon's error instead of an empty list" do
      daemon_refuses()

      assert Storage.volume_names() == {:error, :econnrefused}
    end
  end

  describe "the storage page's attach" do
    test "is refused with the reason when the volume list cannot be read", %{conn: conn} do
      deployment = insert(:deployment)

      {:ok, view, _html} = live(conn, ~p"/storage?tab=volumes")

      view
      |> element("button[phx-click='mount_volume'][phx-value-name='music-library']")
      |> render_click()

      daemon_refuses()

      view
      |> form("form[phx-submit='attach_mount']",
        mount: %{
          "deployment_id" => to_string(deployment.id),
          "type" => "volume",
          "source_choice" => "music-library",
          "container_path" => "/music"
        }
      )
      |> render_submit()

      assert has_element?(view, "#mount-form-error", "econnrefused")
      assert Homelab.Deployments.get_deployment!(deployment.id).volumes_override == nil
    end
  end

  describe "a deployment's Volumes tab" do
    setup do
      template =
        insert(:app_template,
          name: "plex",
          slug: "plex",
          volumes: [
            %{"container_path" => "/music", "source" => "music-library", "type" => "volume"}
          ]
        )

      deployment =
        insert(:deployment,
          app_template: template,
          status: :running,
          external_id: "container_volumes"
        )

      {:ok, deployment: deployment}
    end

    test "shows the daemon's error, not an empty host", %{conn: conn, deployment: dep} do
      daemon_refuses()

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=volumes")
      view |> element("#volumes-edit") |> render_click()

      assert has_element?(view, "#volumes-list-error", "econnrefused")
      refute has_element?(view, "#volumes-none-reported")
    end

    test "a host that answers with no volumes still says so", %{conn: conn, deployment: dep} do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=volumes")
      view |> element("#volumes-edit") |> render_click()

      assert has_element?(view, "#volumes-none-reported")
      refute has_element?(view, "#volumes-list-error")
    end

    test "refuses to save while the list could not be read", %{conn: conn, deployment: dep} do
      daemon_refuses()

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=volumes")
      view |> element("#volumes-edit") |> render_click()

      view
      |> form("#volumes-form", volumes: %{"0" => %{"description" => "Library"}})
      |> render_submit()

      assert has_element?(view, "#flash-error", "econnrefused")
      assert has_element?(view, "#volumes-form")
      assert Homelab.Deployments.get_deployment!(dep.id).volumes_override == nil
    end
  end

  describe "the deploy wizard" do
    setup do
      tenant = insert(:tenant)

      template =
        insert(:app_template,
          name: "TestApp",
          slug: "testapp",
          image: "testapp:latest",
          volumes: [%{"container_path" => "/music", "source" => "music-library"}]
        )

      {:ok, tenant: tenant, template: template}
    end

    test "the config step shows the daemon's error", %{conn: conn, template: template} do
      daemon_refuses()

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      assert has_element?(view, "#wizard-volumes-list-error", "econnrefused")
      refute has_element?(view, "#wizard-volumes", "No volume named")
    end

    test "deploying is refused while the list could not be read", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      daemon_refuses()

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_submit(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "app.example.com",
        "exposure_mode" => "public",
        "volumes" => %{
          "0" => %{"container_path" => "/music", "type" => "volume", "source" => "music-library"}
        },
        "ports" => %{},
        "env" => %{}
      })

      assert has_element?(view, "#flash-error", "econnrefused")
      assert Homelab.Deployments.list_deployments() == []
    end

    test "a review step opened directly reads the list too", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      daemon_refuses()

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=review&template_id=#{template.id}")

      render_submit(view, "deploy", deploy_params(tenant))

      assert has_element?(view, "#flash-error", "econnrefused")
      assert Homelab.Deployments.list_deployments() == []
    end

    test "once the daemon answers again the deploy goes ahead and records the borrow", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      daemon_refuses()
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn ->
        {:ok, [%{name: "music-library", labels: %{}}]}
      end)

      # A path the template has no row for, so the borrow is decided from the list.
      params =
        put_in(deploy_params(tenant), ["volumes", "0", "container_path"], "/library")

      render_submit(view, "deploy", params)

      # The deployment records the volumes it was deployed with; the shared template is
      # left as it was.
      assert [deployment] = Homelab.Deployments.list_deployments()
      assert deployment.app_template_id == template.id

      assert [%{"container_path" => "/library", "source" => "music-library", "borrowed" => true}] =
               deployment.volumes_override

      assert Homelab.Repo.reload!(template).volumes == template.volumes
    end
  end

  defp deploy_params(tenant) do
    %{
      "tenant_id" => to_string(tenant.id),
      "domain" => "app.example.com",
      "exposure_mode" => "public",
      "volumes" => %{
        "0" => %{"container_path" => "/music", "type" => "volume", "source" => "music-library"}
      },
      "ports" => %{},
      "env" => %{}
    }
  end
end
