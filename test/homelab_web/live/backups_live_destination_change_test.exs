defmodule HomelabWeb.BackupsLiveDestinationChangeTest do
  @moduledoc """
  The Backups page's Repository section lists the destination Settings names now, when
  the destination is changed in Settings after the page opened.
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
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    paths = BackupTarget.configure_local()

    template = insert(:app_template, name: "Plex", slug: "destination-change")
    deployment = insert(:deployment, app_template: template, external_id: nil)
    BackupTarget.seed_service!(template.slug, %{"a.txt" => "data"})
    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))

    Map.put(paths, :job, job)
  end

  # Opens the Backups page and waits for the repository listing that mount asks for.
  defp open_backups(conn) do
    {:ok, view, _html} = live(conn, ~p"/backups")
    _ = render(view)
    view
  end

  defp save_destination(conn, target) do
    {:ok, settings, _html} = live(conn, ~p"/settings?section=backups")

    settings
    |> form("#settings-form", %{"target" => target})
    |> render_submit()
  end

  test "a new local root replaces the old one's snapshots", %{
    conn: conn,
    base: base,
    job: job
  } do
    backups = open_backups(conn)
    assert has_element?(backups, "#repository-count", "1 snapshot")
    assert has_element?(backups, "#snapshot-0", job.archive_key)

    new_root = Path.join(base, "elsewhere")
    File.mkdir_p!(new_root)
    save_destination(conn, %{"root" => new_root})
    _ = :sys.get_state(backups.pid)

    assert has_element?(backups, "#repository-empty")
    assert has_element?(backups, "#repository-count", "0 snapshots")
    refute has_element?(backups, "#repository-table")
  end

  test "a destination that cannot be read says so", %{conn: conn} do
    backups = open_backups(conn)
    assert has_element?(backups, "#repository-count", "1 snapshot")

    save_destination(conn, %{"root" => "relative/not/absolute"})
    _ = :sys.get_state(backups.pid)

    assert has_element?(backups, "#repository-error", "Could not read the repository")
    refute has_element?(backups, "#repository-table")
  end

  test "an S3 endpoint without https:// is refused in words", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings?section=backups")
    view |> element("#backup-kind-s3") |> render_click()

    view
    |> form("#settings-form", %{
      "target" => %{
        "s3_endpoint" => "s3.example.com",
        "s3_bucket" => "backups",
        "s3_access_key_id" => "AKIAEXAMPLE",
        "s3_secret_access_key" => "secret"
      }
    })
    |> render_submit()

    assert has_element?(view, "#flash-error", "s3.example.com does not start with https://")
  end
end
