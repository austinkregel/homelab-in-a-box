defmodule HomelabWeb.DonorStoppedChildLiveTest do
  @moduledoc """
  Stopping a netns donor from the deployment page, the Apps list and the space page
  stops its children with it, and a child stopped that way says so, naming the donor,
  on each of those pages.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    tenant = insert(:tenant, name: "Media")

    template = fn name ->
      insert(:app_template,
        name: name,
        exposure_mode: :service,
        ports: [],
        volumes: [],
        required_env: [],
        default_env: %{}
      )
    end

    donor =
      insert(:deployment,
        tenant: tenant,
        app_template: template.("Gluetun"),
        domain: nil,
        status: :running,
        external_id: "vpn_container"
      )

    sonarr =
      insert(:deployment,
        tenant: tenant,
        app_template: template.("Sonarr"),
        domain: nil,
        network_parent_id: donor.id,
        netns_parent_external_id: "vpn_container",
        status: :running,
        external_id: "sonarr_container"
      )

    radarr =
      insert(:deployment,
        tenant: tenant,
        app_template: template.("Radarr"),
        domain: nil,
        network_parent_id: donor.id,
        status: :stopped,
        external_id: nil,
        stop_reason: :operator
      )

    %{tenant: tenant, donor: donor, sonarr: sonarr, radarr: radarr}
  end

  defp row(deployment), do: Deployments.get_deployment!(deployment.id)

  # Every container the orchestrator is asked to remove is reported back, in order.
  defp undeploy_reporting(fail \\ %{}) do
    test_pid = self()

    stub(Homelab.Mocks.Orchestrator, :undeploy, fn id ->
      send(test_pid, {:undeployed, id})
      Map.get(fail, id, :ok)
    end)
  end

  defp assert_stack_stopped(ctx) do
    assert_received {:undeployed, "sonarr_container"}
    assert_received {:undeployed, "vpn_container"}

    donor = row(ctx.donor)
    sonarr = row(ctx.sonarr)
    radarr = row(ctx.radarr)

    assert {donor.status, donor.external_id, donor.stop_reason} == {:stopped, nil, :operator}

    assert {sonarr.status, sonarr.external_id, sonarr.stop_reason} ==
             {:stopped, nil, :donor_stopped}

    assert radarr.stop_reason == :operator
  end

  describe "Stop on the donor" do
    test "on its deployment page stops the children with it", %{conn: conn} = ctx do
      undeploy_reporting()
      {:ok, view, _html} = live(conn, ~p"/deployments/#{ctx.donor.id}?tab=overview")

      view |> element("#stop-deployment") |> render_click()
      render_async(view)

      assert_stack_stopped(ctx)
    end

    test "on the Apps list stops the children with it", %{conn: conn} = ctx do
      undeploy_reporting()
      {:ok, view, _html} = live(conn, ~p"/apps")

      view |> element("#app-#{ctx.donor.id}-stop") |> render_click()
      render_async(view)

      assert_stack_stopped(ctx)
      assert has_element?(view, "#app-#{ctx.sonarr.id}-sub", "Stopped because Gluetun is stopped")
    end

    test "on the space page stops the children with it", %{conn: conn} = ctx do
      undeploy_reporting()
      {:ok, view, _html} = live(conn, ~p"/spaces/#{ctx.tenant.id}")

      view |> element("#app-#{ctx.donor.id}-stop") |> render_click()
      render_async(view)

      assert_stack_stopped(ctx)
      assert has_element?(view, "#app-#{ctx.sonarr.id}-sub", "Stopped because Gluetun is stopped")
    end

    test "fails naming the child that could not be stopped, and leaves the donor running",
         %{conn: conn} = ctx do
      undeploy_reporting(%{"sonarr_container" => {:error, "device or resource busy"}})
      {:ok, view, _html} = live(conn, ~p"/deployments/#{ctx.donor.id}?tab=overview")

      view |> element("#stop-deployment") |> render_click()
      render_async(view)

      assert has_element?(
               view,
               "#flash-error",
               "Failed to stop Gluetun: Sonarr, which routes through it, could not be stopped: " <>
                 "device or resource busy"
             )

      refute_received {:undeployed, "vpn_container"}

      donor = row(ctx.donor)
      sonarr = row(ctx.sonarr)
      assert {donor.status, donor.external_id} == {:running, "vpn_container"}

      assert {sonarr.status, sonarr.external_id, sonarr.stop_reason} ==
               {:running, "sonarr_container", nil}
    end
  end

  describe "a child stopped by its donor's stop" do
    setup ctx do
      undeploy_reporting()
      assert {:ok, _} = Deployments.stop_deployment(row(ctx.donor))
      :ok
    end

    test "names the stopped donor on its deployment page", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{ctx.sonarr.id}?tab=overview")

      assert has_element?(
               view,
               "#deployment-status[title='Stopped because Gluetun is stopped']",
               "Stopped"
             )

      assert has_element?(view, "#donor-stopped", "Stopped because Gluetun is stopped")
      assert has_element?(view, "#donor-stopped", "Starting Gluetun starts it again.")

      assert has_element?(
               view,
               "#donor-stopped a#donor-stopped-donor[href='/deployments/#{ctx.donor.id}']",
               "Gluetun"
             )
    end

    test "names the donor on the Apps list and the space page", %{conn: conn} = ctx do
      {:ok, apps, _html} = live(conn, ~p"/apps")
      assert has_element?(apps, "#app-#{ctx.sonarr.id}-sub", "Stopped because Gluetun is stopped")

      {:ok, space, _html} = live(conn, ~p"/spaces/#{ctx.tenant.id}")

      assert has_element?(
               space,
               "#app-#{ctx.sonarr.id}-sub",
               "Stopped because Gluetun is stopped"
             )
    end

    test "says what stopped it while the donor is not stopped", %{conn: conn} = ctx do
      {:ok, _donor} = Deployments.update_status(row(ctx.donor), :deploying)

      {:ok, view, _html} = live(conn, ~p"/deployments/#{ctx.sonarr.id}?tab=overview")
      assert has_element?(view, "#donor-stopped", "Stopped by stopping Gluetun")
      assert has_element?(view, "#donor-stopped", "Start routes it through Gluetun again.")

      {:ok, apps, _html} = live(conn, ~p"/apps")
      assert has_element?(apps, "#app-#{ctx.sonarr.id}-sub", "Stopped by stopping Gluetun")
    end

    test "a child the operator stopped does not name the donor", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{ctx.radarr.id}?tab=overview")
      refute has_element?(view, "#donor-stopped")
      refute has_element?(view, "#deployment-status[title]")

      {:ok, apps, _html} = live(conn, ~p"/apps")
      refute has_element?(apps, "#app-#{ctx.radarr.id}-sub")
    end
  end
end
