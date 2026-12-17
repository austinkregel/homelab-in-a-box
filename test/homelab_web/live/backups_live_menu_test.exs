defmodule HomelabWeb.BackupsLiveMenuTest do
  @moduledoc """
  The Back up now menu lists the same deployments the Coverage table does, re-read
  whenever a backup job changes, so an app created after the page opened can be backed
  up from it once the page has heard of it.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    :ok
  end

  test "a deployment created after the page opened is in the menu once its coverage shows",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/backups")

    deployment = insert(:deployment, app_template: insert(:app_template, slug: "latecomer"))

    # Scheduled for later, so the run is neither queued nor running and the entry is
    # enabled.
    {:ok, _job} =
      Backups.create_backup_job(%{
        deployment_id: deployment.id,
        scheduled_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#coverage-#{deployment.id}")

    view |> element("#backup-now-button") |> render_click()
    assert has_element?(view, "#backup-now-#{deployment.id}:not([disabled])")
    refute has_element?(view, "#backup-dropdown-empty")
  end
end
