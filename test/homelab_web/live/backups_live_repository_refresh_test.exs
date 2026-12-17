defmodule HomelabWeb.BackupsLiveRepositoryRefreshTest do
  @moduledoc """
  The Backups page's Repository section follows the backups written and the deployments
  deleted after it opened.

  It read the repository once, at mount. A snapshot written by a backup that finished
  later was missing until a reload, and the snapshots of a deployment deleted later,
  whose jobs are deleted with it, kept saying they were tracked.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups
  alias Homelab.BackupTarget
  alias Homelab.Deployments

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

    template = insert(:app_template, name: "Plex", slug: "repository-refresh")
    deployment = insert(:deployment, app_template: template, external_id: nil)
    BackupTarget.seed_service!(template.slug, %{"a.txt" => "data"})

    %{deployment: deployment}
  end

  # Opens the page and waits for the repository listing that mount asks for.
  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/backups")
    _ = render(view)
    view
  end

  test "a backup that completes after the page opened shows its snapshot", %{
    conn: conn,
    deployment: deployment
  } do
    view = open(conn)
    assert has_element?(view, "#repository-empty")

    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#repository-count", "1 snapshot")
    assert has_element?(view, "#snapshot-0", job.archive_key)
    assert has_element?(view, "#snapshot-0", "Tracked")
    refute has_element?(view, "#repository-empty")
  end

  test "a snapshot of a deployment deleted after the page opened has no deployment", %{
    conn: conn,
    deployment: deployment
  } do
    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))

    view = open(conn)
    assert has_element?(view, "#repository-count", "1 snapshot")
    assert has_element?(view, "#snapshot-0", "Tracked")

    {:ok, _} = Deployments.delete_deployment(deployment)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#repository-count", "1 snapshot · 1 with no deployment")
    assert has_element?(view, "#snapshot-0", job.archive_key)
    assert has_element?(view, "#snapshot-0", "No deployment")
  end
end
