defmodule HomelabWeb.BackupsLiveNewDeploymentTest do
  @moduledoc """
  The Backups page follows the runs of every deployment, including one created after the
  page opened. It used to subscribe once per deployment that existed at mount, so a run
  of a newer app never showed until a reload.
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

  test "a run of a deployment created after the page opened appears without a reload", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/backups")

    deployment = insert(:deployment, app_template: insert(:app_template, slug: "newcomer"))

    {:ok, job} =
      Backups.create_backup_job(%{deployment_id: deployment.id, scheduled_at: DateTime.utc_now()})

    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#backup-#{job.id}")
  end
end
