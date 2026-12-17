defmodule HomelabWeb.BackupsLiveOrphanedSnapshotsTest do
  @moduledoc """
  Deleting a run from the Backups page's History leaves its snapshot in the repository,
  and the snapshot still belongs to its deployment while that deployment exists.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups
  alias Homelab.BackupTarget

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

    BackupTarget.configure_local()

    template = insert(:app_template, name: "Plex", slug: "orphaned-snapshots")
    deployment = insert(:deployment, app_template: template, external_id: nil)
    BackupTarget.seed_service!(template.slug, %{"a.txt" => "data"})

    %{deployment: deployment}
  end

  test "deleting a run keeps its snapshot tracked while the deployment exists", %{
    conn: conn,
    deployment: deployment
  } do
    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))

    {:ok, view, _html} = live(conn, ~p"/backups")
    _ = render(view)
    assert has_element?(view, "#snapshot-0", "Tracked")

    view |> element("#delete-backup-#{job.id}") |> render_click()
    _ = :sys.get_state(view.pid)

    refute has_element?(view, "#backup-#{job.id}")
    assert has_element?(view, "#repository-count", "1 snapshot")
    assert has_element?(view, "#snapshot-0", job.archive_key)
    assert has_element?(view, "#snapshot-0", "Tracked")
  end
end
