defmodule Homelab.Backups.InstanceRestoreCutOffDaemonTest do
  @moduledoc """
  A restore of HIAB itself that is killed while the server runs its SQL, with a real server
  on a real daemon (`:integration`; see `Homelab.SwarmTestDaemon`).
  """
  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 300_000

  import Homelab.Factory

  alias Homelab.Backups.{Failure, Instance, Keys}
  alias Homelab.Backups.Instance.{Database, Interrupted, Restore}
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.BackupTarget
  alias Homelab.DaemonPostgres
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Settings
  alias Homelab.SwarmTestDaemon
  alias Homelab.Tenants.Tenant

  @runs Homelab.Backups.RunSupervisor
  @session "homelab-instance-restore"

  setup do
    SwarmTestDaemon.use!(global: true)
    target = BackupTarget.configure_local(daemon: false)
    start_supervised!({Task.Supervisor, name: @runs})

    on_exit(fn ->
      Settings.evict("backup_recovery_key_escrowed")
      for helper <- helpers(), do: :ok = HelperContainer.remove(helper["Id"])
    end)

    {:ok, key} = Keys.read()
    lost = DaemonPostgres.start!("postgres:17-alpine")
    lost |> DaemonPostgres.use!() |> DaemonPostgres.migrate!()
    :ok = Keys.mark_escrowed()
    insert(:tenant, name: "Orchard", slug: "orchard")

    # The space takes twenty seconds to be put in anywhere but here: once when the restore is
    # tried, and once when it is done.
    DaemonPostgres.query!(lost, """
    ALTER TABLE tenants ADD CONSTRAINT slow CHECK (
      pg_sleep(CASE WHEN current_database() = 'hiab' THEN 0 ELSE 20 END)::text IS NOT NULL
    )
    """)

    slow = back_up!()
    DaemonPostgres.query!(lost, "ALTER TABLE tenants DROP CONSTRAINT slow")
    whole = back_up!()

    DaemonPostgres.query!(lost, "CREATE DATABASE new")
    new = Keyword.put(lost, :database, "new")
    DaemonPostgres.first_start!(new)
    System.put_env("HOMELAB_SECRETS_DIR", Path.join(target.base, "new-secrets"))
    DaemonPostgres.use!(Keyword.put(new, :pool_size, 1))

    %{config: %{root: target.backup_root}, key: key, slow: slow, whole: whole, new: new}
  end

  defp back_up! do
    {:ok, backup} = Instance.request_backup()
    {:ok, running} = Instance.start_run(backup)
    {:ok, %{status: :completed} = ended} = Instance.run(running)
    ended
  end

  defp restore(backup, ctx) do
    with {:ok, server} <- Restore.check(),
         {:ok, plan} <- Restore.prepare(backup.manifest, LocalDisk, ctx.config, ctx.key, server),
         do: Restore.finish(plan)
  end

  defp kill_while_loading!(ctx) do
    repo = Repo.get_dynamic_repo()

    task =
      Task.Supervisor.async_nolink(@runs, fn ->
        Repo.put_dynamic_repo(repo)
        restore(ctx.slow, ctx)
      end)

    await_sleep(task.ref)
    Process.exit(task.pid, :kill)
    ref = task.ref
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}

    assert [_pid] = Database.sessions(@session)
    assert [_helper] = helpers()
  end

  defp await_sleep(ref, attempts \\ 600) do
    asleep =
      "SELECT 1 FROM pg_stat_activity WHERE application_name = $1 AND wait_event = 'PgSleep'"

    receive do
      {^ref, result} -> flunk("The restore ended: #{inspect(result)}")
      {:DOWN, ^ref, _, _, reason} -> flunk("The restore crashed: #{inspect(reason)}")
    after
      100 ->
        if attempts == 0, do: flunk("The restore never got to filling the database")

        unless Database.restore_unfinished?() and Repo.query!(asleep, [@session]).num_rows == 1,
          do: await_sleep(ref, attempts - 1)
    end
  end

  defp helpers do
    filters = URI.encode_www_form(~s({"label":["homelab.helper"]}))
    {:ok, containers} = Client.get("/containers/json?all=true&filters=#{filters}")
    containers
  end

  test "is ended by the next one, which goes on from there", ctx do
    kill_while_loading!(ctx)

    assert {:ok, %{spaces: 1}} = restore(ctx.whole, ctx)
    assert Repo.all(Tenant) |> Enum.map(& &1.name) == ["Orchard"]
    refute Database.restore_unfinished?()
    assert Database.sessions(@session) == []
    assert helpers() == []
    assert Interrupted.settle!() == :ok
  end

  test "is ended by a start of HIAB, which does not go on", ctx do
    kill_while_loading!(ctx)

    error = assert_raise RuntimeError, &Interrupted.settle!/0
    assert error.message =~ "A restore of HIAB was not finished"
    assert error.message =~ "Homelab.Release.Restore.run()"
    assert Database.tables() == [Database.restore_marker()]
    assert Database.sessions(@session) == []
    assert helpers() == []

    # Every start says so, until a restore has worked.
    assert_raise RuntimeError, &Interrupted.settle!/0
    assert {:ok, %{spaces: 1}} = restore(ctx.whole, ctx)
    assert Interrupted.settle!() == :ok
  end

  test "is left alone while its command lives, by both", ctx do
    kill_while_loading!(ctx)

    command =
      start_supervised!({
        Postgrex,
        Keyword.merge(ctx.new,
          pool_size: 1,
          parameters: [application_name: "homelab-restore-command"]
        )
      })

    Postgrex.query!(command, "SELECT 1", [])

    assert Restore.check() == {:error, :restore_running}
    assert Failure.describe(:restore_running).summary =~ "is running"
    assert_raise RuntimeError, ~r/is being restored/, &Interrupted.settle!/0
    assert [_pid] = Database.sessions(@session)
    assert [_helper] = helpers()
  end

  test "leaves the helper of another HIAB's restore on the same daemon", ctx do
    kill_while_loading!(ctx)
    other = Keyword.put(ctx.new, :database, "postgres")
    DaemonPostgres.use!(Keyword.put(other, :pool_size, 1))

    assert {:ok, _server} = Restore.check()
    assert [_helper] = helpers()
  end
end
