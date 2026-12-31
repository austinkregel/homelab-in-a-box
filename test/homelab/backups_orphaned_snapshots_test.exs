defmodule Homelab.BackupsOrphanedSnapshotsTest do
  @moduledoc """
  A snapshot in the backup repository has no deployment only when no deployment it
  belongs to exists: neither the deployment of a backup job that recorded it, nor the one
  its manifest names, nor, without a manifest, one of the service whose directory it
  archived.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.BackupTarget
  alias Homelab.Deployments

  setup do
    paths = BackupTarget.configure_local()
    template = insert(:app_template, slug: "orphan-check")
    deployment = insert(:deployment, app_template: template, external_id: nil)
    BackupTarget.seed_service!(template.slug, %{"a.txt" => "data"})

    Map.merge(paths, %{deployment: deployment, template: template})
  end

  defp state_of(key) do
    assert {:ok, objects} = Backups.repo_snapshots()
    assert %{state: state} = Enum.find(objects, &(&1.id == key))
    state
  end

  defp write_archive!(root, key) do
    frames = Path.join([root, key, "frames"])
    File.mkdir_p!(frames)
    File.write!(Path.join(frames, "00000000"), "x")
  end

  test "a snapshot whose backup job was deleted still has its deployment", %{
    deployment: deployment
  } do
    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
    {:ok, _} = Backups.delete_backup_job(job)

    assert state_of(job.archive_key) == :tracked
  end

  test "a snapshot of a service that is deployed, with no job and no manifest, has no record",
       %{backup_root: root, template: template} do
    key = "#{template.slug}/19990101T000000Z"
    write_archive!(root, key)

    assert state_of(key) == :unrecorded
  end

  test "a snapshot of a deployment that was deleted has no deployment", %{
    deployment: deployment
  } do
    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
    {:ok, _} = Deployments.delete_deployment(deployment)

    assert state_of(job.archive_key) == :orphaned
  end

  test "a snapshot of a service nothing deploys has no deployment", %{backup_root: root} do
    key = "never-deployed/19990101T000000Z"
    write_archive!(root, key)

    assert state_of(key) == :orphaned
  end

  # The job names its deployment whatever the archive's directory is called, so a
  # template whose slug changed after the backup keeps its snapshots.
  test "a snapshot a job recorded has that job's deployment after its service is renamed", %{
    deployment: deployment,
    template: template
  } do
    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
    {:ok, _} = template |> Ecto.Changeset.change(slug: "orphan-check-renamed") |> Repo.update()

    assert state_of(job.archive_key) == :tracked
  end
end
