defmodule Homelab.SelfRestartTest do
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Backups.RestoreRun
  alias Homelab.Deployments.Release
  alias Homelab.Mocks.DockerClient
  alias Homelab.SelfRestart

  @id "a1b2c3d4e5f6"

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    previous = System.get_env("HOSTNAME")
    System.put_env("HOSTNAME", @id)

    on_exit(fn ->
      if previous, do: System.put_env("HOSTNAME", previous), else: System.delete_env("HOSTNAME")
    end)
  end

  defp release!(status) do
    deployment = insert(:deployment)

    Repo.insert!(%Release{
      status: status,
      tenant_id: deployment.tenant_id,
      app_template_id: deployment.app_template_id,
      deployment_id: deployment.id
    })
  end

  test "restarts HIAB when nothing would be interrupted" do
    release!(:running)
    insert(:backup_job, status: :completed)
    insert(:backup_job, status: :pending)

    expect(DockerClient, :post, fn "/containers/" <> @id <> "/restart", nil, _ -> {:ok, ""} end)
    assert SelfRestart.run() == :ok
  end

  test "is refused while a release, a backup or a restore is running, and asks nothing" do
    for status <- Release.active_statuses(), do: release!(status)
    backup = insert(:backup_job, status: :running)
    Repo.insert!(%RestoreRun{status: :running, backup_job_id: backup.id})

    assert {:error, {:busy, work} = reason} = SelfRestart.run()
    assert work == ["#{length(Release.active_statuses())} deployments", "1 backup", "1 restore"]
    assert SelfRestart.check() == {:error, reason}

    assert SelfRestart.describe(reason) =~ "while work is running: 3 deployments, 1 backup"
  end

  test "is refused outside a container" do
    System.put_env("HOSTNAME", "workstation.local")
    assert SelfRestart.run() == {:error, :not_in_a_container}
    assert SelfRestart.describe(:not_in_a_container) =~ "Restart it yourself"
  end

  test "says what the daemon refused with" do
    expect(DockerClient, :post, fn _, _, _ -> {:error, {:http_error, 500, "no"}} end)
    assert {:error, reason} = SelfRestart.run()
    assert SelfRestart.describe(reason) =~ "500"
  end
end
