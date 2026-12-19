defmodule Homelab.Backups.AppDataDaemonTest do
  @moduledoc """
  Backing up and restoring real containers on a real daemon (`:integration`; see
  `Homelab.SwarmTestDaemon`).

  Nothing here writes an app's files from the test's own filesystem: the app's volumes and
  folders are on the daemon's host, which HIAB's container never sees.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag timeout: 300_000

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{Archive, BackupJob, Contents, Hold, ReadError, Restore, TargetConfig}
  alias Homelab.BackupTarget
  alias Homelab.Deployments
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Orchestrators.{DockerEngine, DockerSwarm}
  alias Homelab.SwarmTestDaemon

  setup do
    SwarmTestDaemon.use!(global: true)
    SwarmTestDaemon.pull!(HelperContainer.image())
    use_orchestrator(DockerEngine)
    target = BackupTarget.configure_local(compression: "gzip", daemon: false)

    name = "hiabtest-backup-#{System.unique_integer([:positive])}"
    folder = "/srv/#{name}"

    on_exit(fn ->
      host!("""
      set -e
      if grep -q ' #{folder}/config/deep/drive ' /proc/mounts; then umount #{folder}/config/deep/drive; fi
      if grep -q ' #{folder}/config/one-file ' /proc/mounts; then umount #{folder}/config/one-file; fi
      rm -rf #{folder}
      """)
    end)

    %{name: name, folder: folder, target: target}
  end

  defp use_orchestrator(driver) do
    previous = Application.get_env(:homelab, :orchestrator)
    Application.put_env(:homelab, :orchestrator, driver)
    on_exit(fn -> Application.put_env(:homelab, :orchestrator, previous) end)
  end

  # -- the daemon's host --

  # Runs `script` as root on the daemon's host, in its own mount namespace.
  defp host!(script) do
    url = System.fetch_env!("HOMELAB_TEST_DOCKER_URL")

    {output, status} =
      System.cmd(
        "docker",
        ~w(-H #{String.replace_prefix(url, "http://", "tcp://")} run --rm --privileged --pid=host) ++
          [HelperContainer.image(), "nsenter", "-t", "1", "-m", "sh", "-c", script],
        stderr_to_stdout: true
      )

    assert status == 0, output
    output
  end

  defp exec!(container, command) do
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

  defp running?(container) do
    assert {:ok, %{"State" => %{"Running" => running}}} =
             Client.get("/containers/#{container}/json")

    running
  end

  defp start!(name, body) do
    id = SwarmTestDaemon.create_container!(name, body)
    assert {:ok, _} = Client.post("/containers/#{id}/start")
    id
  end

  @idle ["sh", "-c", "trap 'exit 0' TERM; sleep 100000 & wait"]

  defp idle!(name, mounts, host_config \\ %{}) do
    start!(name, %{
      "Image" => HelperContainer.image(),
      "Cmd" => @idle,
      "HostConfig" => Map.put(host_config, "Mounts", mounts)
    })
  end

  defp bind(source, target), do: %{"Type" => "bind", "Source" => source, "Target" => target}

  # -- the app --

  defp deployment!(name, external_id, attrs \\ []) do
    template = insert(:app_template, slug: name, name: name, volumes: [])

    insert(
      :deployment,
      Keyword.merge([app_template: template, external_id: external_id, status: :running], attrs)
    )
  end

  defp back_up!(deployment) do
    job = insert(:backup_job, deployment: deployment)
    assert {:ok, %BackupJob{} = job} = Backups.execute_backup(job)
    assert {job.status, job.error_message} == {:completed, nil}
    job
  end

  defp restore(job) do
    assert {:ok, _restore} = Backups.request_restore(job.id)
    [restore] = Backups.list_pending_restores()
    assert {:ok, restore} = Backups.start_restore(restore)
    Backups.run_restore(restore)
  end

  defp restore!(job) do
    assert {:ok, restore} = restore(job)
    assert {restore.status, restore.error_message} == {:completed, nil}
  end

  defp paths(job), do: Enum.map(job.manifest["mounts"], & &1["path"])
  defp skipped(job), do: Map.new(job.manifest["skipped"], &{&1["path"], &1["reason"]})

  defp helpers_left do
    filters = URI.encode(Jason.encode!(%{"label" => ["homelab.helper"]}))
    assert {:ok, containers} = Client.get("/containers/json?all=true&filters=#{filters}")
    containers
  end

  describe "a real Postgres" do
    @postgres "postgres:16-alpine"
    @data "/var/lib/postgresql/data"

    setup %{name: name} do
      SwarmTestDaemon.pull!(@postgres)

      id =
        start!(name, %{
          "Image" => @postgres,
          "Env" => ["POSTGRES_PASSWORD=secret"],
          "HostConfig" => %{
            "Mounts" => [%{"Type" => "volume", "Source" => "#{name}-data", "Target" => @data}]
          }
        })

      await_postgres(id)

      psql!(
        id,
        "create table books as select g as id, md5(g::text) as title from generate_series(1, 20000) g"
      )

      %{container: id, deployment: deployment!(name, id)}
    end

    # Over TCP: the image's first start runs a temporary server that listens on its
    # socket only.
    defp await_postgres(id, tries \\ 120) do
      case exec!(id, ["pg_isready", "-h", "127.0.0.1", "-U", "postgres"]) do
        {0, _} -> :ok
        {_, output} when tries == 0 -> flunk("Postgres did not come up: #{output}")
        _ -> Process.sleep(500) && await_postgres(id, tries - 1)
      end
    end

    defp psql!(id, sql) do
      assert {0, output} =
               exec!(id, [
                 "psql",
                 "-h",
                 "127.0.0.1",
                 "-U",
                 "postgres",
                 "-v",
                 "ON_ERROR_STOP=1",
                 "-Atc",
                 sql
               ])

      output
    end

    @fingerprint "select count(*) || ' ' || md5(string_agg(id || title, ',' order by id)) from books"

    test "comes back with the rows it was backed up with", %{
      container: id,
      deployment: deployment
    } do
      before = psql!(id, @fingerprint)
      assert "20000 " <> _ = before

      job = back_up!(deployment)
      assert paths(job) == [@data]
      assert job.size_bytes > 20_000_000
      assert running?(id)
      assert :ok = Backups.verify_backup(job)

      await_postgres(id)
      psql!(id, "delete from books where id > 5; insert into books values (0, 'written since')")
      assert psql!(id, "select count(*) from books") == "6"

      restore!(job)

      assert running?(id)
      await_postgres(id)
      assert psql!(id, @fingerprint) == before
      assert {0, "70:70 700"} = exec!(id, ["stat", "-c", "%u:%g %a", @data])
      assert helpers_left() == []
      assert Hold.active() == []
    end
  end

  describe "an app with folders" do
    # A folder of the app's, with another of its folders mounted inside it, a file mounted
    # on its own, a symlink for a source, and a filesystem of the host's mounted inside
    # the first.
    setup %{name: name, folder: folder} do
      host!("""
      set -e
      mkdir -p #{folder}/config/deep/drive #{folder}/library #{folder}/real
      mount -t tmpfs -o size=1m drive #{folder}/config/deep/drive
      echo 'on the drive' > #{folder}/config/deep/drive/song
      echo one > '#{folder}/config/a file with spaces'
      echo hidden > #{folder}/config/.hidden
      echo deep > #{folder}/config/deep/inside
      ln -s .hidden #{folder}/config/link
      echo book > #{folder}/library/book
      echo real > #{folder}/real/thing
      ln -s #{folder}/real #{folder}/linked
      echo 'port: 1' > #{folder}/app.yaml
      chown 472:0 #{folder}/config/.hidden
      chmod 640 #{folder}/config/.hidden
      """)

      id =
        idle!(name, [
          bind("#{folder}/config", "/config"),
          bind("#{folder}/library", "/config/library"),
          bind("#{folder}/linked", "/linked"),
          bind("#{folder}/app.yaml", "/app.yaml"),
          bind("/var/run/docker.sock", "/var/run/docker.sock")
        ])

      %{container: id, deployment: deployment!(name, id)}
    end

    defp listing(folder) do
      host!("""
      cd #{folder} && find . -path './config/deep/drive/*' -prune -o -exec stat -c '%n %F %u:%g %a' {} ';' | sort
      find . -type f ! -path './config/deep/drive/*' -exec sha256sum {} ';' | sort
      """)
    end

    test "is backed up whole, without what is not its own files", %{deployment: deployment} do
      volumes = volumes()
      job = back_up!(deployment)
      assert volumes() == volumes

      assert Enum.sort(paths(job)) == ["/app.yaml", "/config", "/config/library", "/linked"]

      assert skipped(job) == %{
               "/var/run/docker.sock" => "not_files",
               "/config/deep/drive" => "memory"
             }
    end

    defp volumes do
      assert {:ok, %{"Volumes" => volumes}} = Client.get("/volumes")
      volumes |> Enum.map(& &1["Name"]) |> Enum.sort()
    end

    test "is backed up and put back around a folder that is left out", %{
      deployment: deployment,
      folder: folder
    } do
      Repo.update!(
        Ecto.Changeset.change(deployment.app_template,
          volumes: [
            %{
              "container_path" => "/config/library",
              "source" => "#{folder}/library",
              "type" => "bind"
            }
          ]
        )
      )

      deployment = Deployments.get_deployment!(deployment.id)
      whole = back_up!(deployment)
      assert :ok = Backups.put_left_out(deployment, "/config/library", true)

      job = back_up!(deployment)
      assert Enum.sort(paths(job)) == ["/app.yaml", "/config", "/linked"]
      assert %{"/config/library" => "left_out"} = skipped(job)

      host!("echo changed > #{folder}/library/book; echo changed > #{folder}/app.yaml")
      restore!(job)
      assert host!("cat #{folder}/library/book #{folder}/app.yaml") == "changed\nport: 1\n"

      # A backup from before it was left out still holds it, and puts it back.
      restore!(whole)
      assert host!("cat #{folder}/library/book") == "book\n"
    end

    # A disk that is not mounted leaves an empty folder, which is still a folder on disk.
    test "is refused when the disk mounted inside one of them is gone", %{
      deployment: deployment,
      folder: folder
    } do
      host!("""
      set -e
      umount #{folder}/config/deep/drive
      mkdir -p #{folder}/real/disk
      mount --bind #{folder}/real/disk #{folder}/config/deep/drive
      """)

      job = back_up!(deployment)
      assert "/config/deep/drive" in paths(job)

      host!("umount #{folder}/config/deep/drive")
      assert {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
      assert job.status == :failed
      assert job.error_message =~ "#{folder}/config/deep/drive"
    end

    test "is refused when one of its files has something mounted on it", %{
      deployment: deployment,
      container: id,
      folder: folder
    } do
      host!("cd #{folder} && touch config/one-file && mount --bind real/thing config/one-file")

      assert {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
      assert job.status == :failed
      assert job.error_message =~ "#{folder}/config/one-file"
      assert running?(id)
    end

    test "is put back exactly, and the drive mounted inside it is left alone", %{
      container: id,
      deployment: deployment,
      folder: folder
    } do
      before = listing(folder)
      job = back_up!(deployment)

      host!("""
      set -e
      cd #{folder}
      rm config/.hidden config/link library/book
      echo changed > 'config/a file with spaces'
      echo new > config/new
      echo new > config/deep/new
      chmod 700 config/deep
      echo 'port: 2' > app.yaml
      chmod 600 app.yaml
      echo changed > real/thing
      """)

      refute listing(folder) == before

      restore!(job)

      assert listing(folder) == before
      assert running?(id)
      # The same mount, still mounted, with what is on it.
      assert host!("cat #{folder}/config/deep/drive/song") =~ "on the drive"
      assert host!("grep -c ' #{folder}/config/deep/drive ' /proc/mounts") =~ "1"
      assert host!("stat -c %a #{folder}/config/deep/drive") =~ "1777"
      # And the app sees the file it has mounted, not one that replaced it.
      assert {0, "port: 1"} = exec!(id, ["cat", "/app.yaml"])
      assert helpers_left() == []
    end

    test "is as it was when the archive cannot be read to its end", %{
      container: id,
      deployment: deployment,
      folder: folder
    } do
      job = back_up!(deployment)
      host!("echo newer > #{folder}/config/newer; echo 'port: 3' > #{folder}/app.yaml")
      now = listing(folder)

      {:ok, hold} = Hold.acquire(deployment, :restore)
      {:ok, hold} = Hold.pause(hold)
      refute running?(id)

      assert {:error, {:frame_tampered, 7}} =
               Restore.replace(hold, pairs(job, hold), cut_short(job))

      assert listing(folder) == now
      assert host!("cat #{folder}/config/deep/drive/song") =~ "on the drive"
      assert {:ok, []} = Hold.release(hold)
      assert running?(id)
    end

    test "is put back when HIAB dies part way through a restore", %{
      container: id,
      deployment: deployment,
      folder: folder
    } do
      job = back_up!(deployment)
      host!("echo newer > #{folder}/config/newer; echo 'port: 3' > #{folder}/app.yaml")
      now = listing(folder)

      {:ok, hold} = Hold.acquire(deployment, :restore)
      {:ok, hold} = Hold.pause(hold)
      pairs = pairs(job, hold)
      test = self()

      stuck = fn ->
        {:ok, chunks} = read(job)

        {:ok,
         Stream.concat(
           Stream.take(chunks, 1),
           Stream.resource(
             fn -> nil end,
             fn _ ->
               send(test, :streaming)
               Process.sleep(:infinity)
             end,
             fn _ -> :ok end
           )
         )}
      end

      {runner, ref} = spawn_monitor(fn -> Restore.replace(hold, pairs, stuck) end)
      assert_receive :streaming, 30_000
      Process.exit(runner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^runner, :killed}

      refute listing(folder) == now
      assert [orphan] = Backups.orphaned_holds([])
      assert Backups.recover_holds([orphan]) == []

      assert listing(folder) == now
      assert host!("cat #{folder}/config/deep/drive/song") =~ "on the drive"
      assert running?(id)
      assert helpers_left() == []
      assert Hold.active() == []
    end

    defp read(job) do
      {:ok, target, config} = TargetConfig.resolve()
      Archive.read(job.manifest, target, config)
    end

    # Enough of the archive to have written some files, then a bad frame.
    defp cut_short(job) do
      fn ->
        {:ok, chunks} = read(job)
        tar = chunks |> Enum.to_list() |> IO.iodata_to_binary()
        half = binary_part(tar, 0, div(byte_size(tar), 2))

        {:ok,
         Stream.concat(
           [half],
           Stream.map([nil], fn _ ->
             raise ReadError, reason: {:frame_tampered, 7}
           end)
         )}
      end
    end

    defp pairs(job, hold) do
      {:ok, plan} =
        Contents.plan(
          Deployments.get_deployment!(hd(hold.deployment_ids)),
          &Hold.track_helper(hold, &1)
        )

      {:ok, pairs} = Restore.match(job.manifest, plan)
      pairs
    end

    test "is not restored while another container writes to one of its folders", %{
      deployment: deployment,
      container: id,
      folder: folder,
      name: name
    } do
      job = back_up!(deployment)
      idle!("#{name}-other", [bind("#{folder}/library", "/books")])

      assert {:ok, restore} = restore(job)
      assert restore.status == :failed
      assert restore.error_message =~ "#{name}-other"
      assert running?(id)
    end
  end

  test "a folder that holds Docker's own directory is refused before the app is stopped", %{
    name: name
  } do
    id = idle!(name, [Map.put(bind("/", "/host"), "ReadOnly", true)])
    assert {:ok, %{"State" => %{"StartedAt" => started}}} = Client.get("/containers/#{id}/json")

    assert {:ok, job} =
             Backups.execute_backup(insert(:backup_job, deployment: deployment!(name, id)))

    assert job.status == :failed
    assert job.error_message =~ "/host"

    assert {:ok, %{"State" => %{"StartedAt" => ^started, "Running" => true}}} =
             Client.get("/containers/#{id}/json")
  end

  test "an app that was stopped stays stopped", %{name: name} do
    id =
      SwarmTestDaemon.create_container!(name, %{
        "Image" => HelperContainer.image(),
        "Cmd" => @idle,
        "HostConfig" => %{
          "Mounts" => [%{"Type" => "volume", "Source" => "#{name}-data", "Target" => "/data"}]
        }
      })

    back_up!(deployment!(name, id, status: :stopped))
    refute running?(id)
  end

  test "backing up the container that owns a network stops and starts what shares it", %{
    name: name
  } do
    donor = idle!(name, [%{"Type" => "volume", "Source" => "#{name}-data", "Target" => "/data"}])
    child = idle!("#{name}-child", [], %{"NetworkMode" => "container:#{donor}"})

    parent = deployment!(name, donor)
    deployment!("#{name}-child", child, network_parent_id: parent.id)

    {:ok, events} =
      Client.stream_events(%{"type" => ["container"], "event" => ["die", "start"]})

    back_up!(parent)

    order =
      for %{"Action" => action, "id" => id} <- events_until(events, "start", child),
          id in [donor, child],
          do: {action, if(id == donor, do: :donor, else: :child)}

    Req.cancel_async_response(events)

    assert order == [{"die", :child}, {"die", :donor}, {"start", :donor}, {"start", :child}]
    assert running?(donor)
    assert running?(child)
    assert {0, _} = exec!(child, ["ip", "addr", "show", "eth0"])
  end

  defp events_until(events, action, container, acc \\ []) do
    receive do
      message ->
        case Req.parse_message(events, message) do
          {:ok, chunks} ->
            acc =
              acc ++
                for {:data, data} <- chunks,
                    line <- String.split(data, "\n", trim: true),
                    do: Jason.decode!(line)

            if Enum.any?(acc, &match?(%{"Action" => ^action, "id" => ^container}, &1)),
              do: acc,
              else: events_until(events, action, container, acc)

          :unknown ->
            events_until(events, action, container, acc)
        end
    after
      60_000 -> flunk("no #{action} event for #{container}: #{inspect(acc)}")
    end
  end

  describe "a Swarm service" do
    test "is scaled down for the backup and back up after it", %{name: name} do
      use_orchestrator(DockerSwarm)

      assert {:ok, id} =
               DockerSwarm.deploy(%{
                 service_name: name,
                 image: "alpine:3.20",
                 env: %{},
                 command: ["sh", "-c", "echo swarm > /data/file; " <> List.last(@idle)],
                 volumes: [%{source: "#{name}-data", target: "/data", type: "volume"}],
                 network: "#{name}_net",
                 ports: [],
                 labels: %{"homelab.managed" => "true", "homelab.deployment_id" => name},
                 replicas: 1,
                 memory_limit: 0,
                 cpu_limit: 0
               })

      on_exit(fn -> DockerSwarm.undeploy(id) end)
      await_task(id)

      job = back_up!(deployment!(name, id))
      assert paths(job) == ["/data"]
      assert [%{"entries" => 2}] = job.manifest["mounts"]

      assert {:ok, %{"Spec" => %{"Mode" => %{"Replicated" => %{"Replicas" => 1}}}}} =
               Client.get("/services/#{id}")

      await_task(id)
    end

    defp await_task(id, tries \\ 120) do
      case DockerSwarm.get_service(id) do
        {:ok, %{state: :running}} -> :ok
        other when tries == 0 -> flunk("the service is not running: #{inspect(other)}")
        _ -> Process.sleep(500) && await_task(id, tries - 1)
      end
    end
  end
end
