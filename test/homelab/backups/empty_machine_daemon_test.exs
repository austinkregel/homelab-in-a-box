defmodule Homelab.Backups.EmptyMachineDaemonTest do
  @moduledoc """
  Restoring an app's backup on a machine that never had the app, on a real daemon
  (`:integration`; see `Homelab.SwarmTestDaemon`).

  HIAB's own records are there, as they are once HIAB itself has been restored
  (`Homelab.Backups.Instance.Restore`): the app, its backup, and what was behind its
  mounts on the old machine. Its container, volume and folder are not.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag timeout: 300_000

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.Mount
  alias Homelab.BackupTarget
  alias Homelab.Deployments
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.SwarmTestDaemon

  # What an app does at its first start: with nothing in its volume, it starts afresh.
  @app """
  [ -e /data/library ] || echo 'a new, empty library' > /data/library
  trap 'exit 0' TERM
  sleep 100000 & wait
  """

  setup do
    SwarmTestDaemon.use!(global: true)
    SwarmTestDaemon.pull!(HelperContainer.image())

    previous = Application.get_env(:homelab, :orchestrator)
    Application.put_env(:homelab, :orchestrator, DockerEngine)
    on_exit(fn -> Application.put_env(:homelab, :orchestrator, previous) end)

    BackupTarget.configure_local(compression: "gzip", daemon: false)

    name = "hiabtest-empty-#{System.unique_integer([:positive])}"
    folder = "/srv/#{name}"
    host!("mkdir -p #{folder}")

    deployment = deployment!(name, folder)
    [%{source: volume}, _folder] = SpecBuilder.volumes(deployment)

    on_exit(fn ->
      host!("rm -rf #{folder}")
      Req.delete!("#{url()}/containers/#{container_name(deployment)}?force=true&v=true")
      Req.delete!("#{url()}/volumes/#{volume}?force=true")
    end)

    %{deployment: deploy!(deployment), folder: folder, volume: volume}
  end

  defp url, do: System.fetch_env!("HOMELAB_TEST_DOCKER_URL")

  # Runs `script` as root on the daemon's host, in its own mount namespace.
  defp host!(script) do
    daemon = String.replace_prefix(url(), "http://", "tcp://")

    {output, status} =
      System.cmd(
        "docker",
        ~w(-H #{daemon} run --rm --privileged --pid=host #{HelperContainer.image()}) ++
          ["nsenter", "-t", "1", "-m", "sh", "-c", script],
        stderr_to_stdout: true
      )

    assert status == 0, output
    output
  end

  defp deployment!(name, folder) do
    template =
      insert(:app_template,
        slug: name,
        name: name,
        image: HelperContainer.image(),
        ports: [],
        exposure_mode: :service,
        health_check: %{},
        command: ["sh", "-c", @app],
        volumes: [
          %{"container_path" => "/data"},
          %{"container_path" => "/config", "type" => "bind", "source" => folder}
        ]
      )

    insert(:deployment, app_template: template, domain: nil)
  end

  defp container_name(%{tenant: tenant, app_template: template}),
    do: SpecBuilder.service_name(tenant, template)

  defp deploy!(deployment) do
    deployment = Deployments.get_deployment!(deployment.id)
    assert {:ok, spec} = SpecBuilder.build(deployment, acme_ready?: false)
    assert {:ok, id} = DockerEngine.deploy(spec)

    assert {:ok, deployment} =
             Deployments.update_deployment(deployment, %{external_id: id, status: :running})

    await_file(deployment, "/data/library")
    Deployments.get_deployment!(deployment.id)
  end

  defp await_file(deployment, path, tries \\ 50) do
    case exec(deployment, ["cat", path]) do
      {0, _contents} -> :ok
      {_, output} when tries == 0 -> flunk("#{path} was not written: #{output}")
      _ -> Process.sleep(100) && await_file(deployment, path, tries - 1)
    end
  end

  defp exec(%{external_id: container}, command) do
    assert {:ok, %{"Id" => exec}} =
             Client.post("/containers/#{container}/exec", %{
               "Cmd" => command,
               "Tty" => true,
               "AttachStdout" => true,
               "AttachStderr" => true
             })

    assert {:ok, output} = Client.post("/exec/#{exec}/start", %{"Tty" => true, "Detach" => false})
    assert {:ok, %{"ExitCode" => code}} = Client.get("/exec/#{exec}/json")
    {code, output |> to_string() |> String.trim()}
  end

  defp back_up!(deployment) do
    assert {:ok, %BackupJob{} = job} =
             Backups.execute_backup(insert(:backup_job, deployment: deployment))

    assert {job.status, job.error_message} == {:completed, nil}
    job
  end

  defp restore(job) do
    assert {:ok, _restore} = Backups.request_restore(job.id)
    [restore] = Backups.list_pending_restores()
    assert {:ok, restore} = Backups.start_restore(restore)
    assert {:ok, restore} = Backups.run_restore(restore)
    {restore.status, restore.error_message}
  end

  defp lose_the_machine!(deployment, folder, volume) do
    assert {:ok, _} = Client.delete("/containers/#{deployment.external_id}?force=true&v=true")
    assert {:ok, _} = Client.delete("/volumes/#{volume}")
    host!("rm -rf #{folder}")
  end

  test "an app deployed again gets its data back from its backup", context do
    %{deployment: deployment, folder: folder, volume: volume} = context

    assert {0, _} = exec(deployment, ["sh", "-c", "echo 'ten years of photos' > /data/library"])
    host!("echo 'port: 1' > #{folder}/app.yaml; chown 472:0 #{folder}/app.yaml")
    job = back_up!(deployment)

    lose_the_machine!(deployment, folder, volume)

    # Before the app is deployed there is nothing to put its files back into, and no new
    # backup can take the place of the one that has them.
    assert {:failed, message} = restore(job)
    assert message =~ "The volume #{volume} does not exist."
    assert {:ok, failed} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
    assert failed.status == :failed
    assert {:error, {:not_found, _}} = Client.get("/volumes/#{volume}")

    host!("mkdir -p #{folder}")
    deployment = deploy!(deployment)
    assert {0, "a new, empty library"} = exec(deployment, ["cat", "/data/library"])

    assert restore(job) == {:completed, nil}

    assert {0, "ten years of photos"} = exec(deployment, ["cat", "/data/library"])
    assert {0, "port: 1"} = exec(deployment, ["cat", "/config/app.yaml"])
    assert host!("stat -c %u:%g #{folder}/app.yaml") == "472:0\n"
  end

  # The new machine's disk need not have the old one's filesystem. HIAB cannot tell a disk
  # that moved from one that is not mounted, so it asks, and restores once answered.
  test "a folder on another filesystem than before is asked about, then restored", context do
    %{deployment: deployment, folder: folder, volume: volume} = context
    host!("echo 'port: 1' > #{folder}/app.yaml")
    job = back_up!(deployment)

    lose_the_machine!(deployment, folder, volume)

    {1, _} =
      Repo.update_all(from(m in Mount, where: m.container_path == "/config"),
        set: [filesystem: "some-other-fs"]
      )

    host!("mkdir -p #{folder}")
    deployment = deploy!(deployment)

    assert {:failed, message} = restore(job)
    assert message =~ "which was on a some-other-fs filesystem when HIAB last looked"
    assert message =~ "say under Volumes that the folder has moved"

    assert :ok = Backups.confirm_mount(deployment, "/config")
    assert restore(job) == {:completed, nil}
    assert {0, "port: 1"} = exec(deployment, ["cat", "/config/app.yaml"])
  end
end
