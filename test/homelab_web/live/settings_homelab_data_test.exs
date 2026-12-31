defmodule HomelabWeb.SettingsHomelabDataTest do
  @moduledoc """
  The Homelab data group of Settings › Backups: whether HIAB's own database and secrets are
  backed up, when, and Back up now.
  """
  use HomelabWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Backups.{Instance, Keys, TargetConfig}
  alias Homelab.Backups.Instance.{Backup, Database}
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.FakeS3
  alias Homelab.Repo
  alias Homelab.Services.{BackupScheduler, BackupSupervisor}
  alias Homelab.Settings
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    target = BackupTarget.configure_local(daemon: false)
    on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
    {:ok, target}
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=backups")
    view
  end

  defp run!(put \\ []) do
    if is_nil(Process.whereis(DumpDaemon)), do: DumpDaemon.use!("a dump")

    if is_nil(Process.whereis(Homelab.Backups.RunSupervisor)),
      do: start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})

    DumpDaemon.put([exit: {0, ""}] ++ put)
    {:ok, backup} = Instance.request_backup()
    {:ok, running} = Instance.start_run(backup)
    {:ok, ended} = Instance.run(running)
    ended
  end

  # Both the database and the secrets say `word`, in `tone`.
  defp assert_state(view, tone, word) do
    for row <- ~w(database secrets),
        do: assert(has_element?(view, "#homelab-data-#{row} .hl-pill.hl-#{tone}", word))
  end

  describe "what is backed up" do
    test "is the volumes, when HIAB runs its database", %{conn: conn} do
      Application.put_env(:homelab, :provision_database, true)
      on_exit(fn -> Application.delete_env(:homelab, :provision_database) end)
      view = open(conn)

      assert has_element?(view, "#homelab-data-database .hl-mono", "homelab-iab-postgres-data")
      assert has_element?(view, "#homelab-data-secrets .hl-mono", "homelab-iab-secrets")
      assert has_element?(view, "#homelab-data-database .hl-setting-help", ~r/^\s*Database · \d/)
      assert has_element?(view, "#homelab-data-secrets .hl-setting-help", ~r/^\s*Secrets · \d/)
    end

    test "is the host and the database, when the operator runs it", %{conn: conn} do
      %{host: host, database: database} = Database.connection()

      assert conn
             |> open()
             |> has_element?("#homelab-data-database .hl-mono", "#{host}/#{database}")
    end

    test "is the environment's key, when it is set there", %{conn: conn} do
      previous = System.get_env("SECRET_KEY_BASE")
      System.put_env("SECRET_KEY_BASE", "a key")

      on_exit(fn ->
        if previous,
          do: System.put_env("SECRET_KEY_BASE", previous),
          else: System.delete_env("SECRET_KEY_BASE")
      end)

      assert conn |> open() |> has_element?("#homelab-data-secrets .hl-mono", "SECRET_KEY_BASE")
    end
  end

  describe "before it can run" do
    test "says there is no destination", %{conn: conn} do
      BackupTarget.unconfigure()
      view = open(conn)

      assert_state(view, "warning", "No destination")
      assert has_element?(view, "#homelab-data-next", "None scheduled")
      assert has_element?(view, "#back-up-hiab[disabled]")
      # The schedule is on, and shows so, before there is anywhere to write.
      assert has_element?(view, "#homelab-data-enabled[checked]")
    end

    test "says the recovery key is not stored, until it is confirmed", %{conn: conn} do
      view = open(conn)
      assert_state(view, "warning", "Recovery key not stored")
      assert has_element?(view, "#back-up-hiab[disabled]")

      view |> element("#reveal-recovery-key") |> render_click()
      view |> element("#confirm-recovery-key-escrow") |> render_click()

      assert_state(view, "warning", "Not backed up yet")
      assert has_element?(view, "#homelab-data-next time#homelab-data-next-at")
      assert has_element?(view, "#back-up-hiab:not([disabled])")
    end
  end

  # As an earlier version of HIAB recorded it.
  test "a confirmation that does not say of which key has to be given again", %{conn: conn} do
    {:ok, _} = Settings.set("backup_recovery_key_escrowed", "true")
    view = open(conn)

    assert_state(view, "warning", "Confirm the recovery key")
    assert has_element?(view, "#homelab-data-next", "None scheduled")
    assert has_element?(view, "#homelab-data-now .hl-setting-help", "confirmed once more")
    assert has_element?(view, "#recovery-key-escrow.hl-warning", "Confirm again")
    assert has_element?(view, "#recovery-key-confirm-again", "may not be the key you stored")

    view |> element("#reveal-recovery-key") |> render_click()
    assert has_element?(view, "#recovery-key-value", Keys.format(Keys.ensure!()))
    assert has_element?(view, "#recovery-key-revealed-row", "The same as the one you stored?")
    view |> element("#confirm-recovery-key-escrow") |> render_click()

    assert_state(view, "warning", "Not backed up yet")
    assert has_element?(view, "#recovery-key-escrow", "Stored off this machine")
    refute has_element?(view, "#recovery-key-confirm-again")
    assert has_element?(view, "#homelab-data-next-at")
  end

  describe "a recovery key that was confirmed" do
    setup do
      :ok = Keys.mark_escrowed()
    end

    test "and is gone is an error, and a new one has to be confirmed too", %{conn: conn} do
      run!()
      File.rm!(Keys.key_path())
      view = open(conn)

      assert_state(view, "error", "Recovery key missing")
      assert has_element?(view, "#back-up-hiab[disabled]")
      # A scheduled run still comes, and fails, which tells the administrators.
      assert has_element?(view, "#homelab-data-next-at")
      assert has_element?(view, "#recovery-key-problem", "not on this machine any more")

      view |> element("#generate-recovery-key", "Generate a new key") |> render_click()
      refute has_element?(view, "#recovery-key-problem")
      assert has_element?(view, "#recovery-key-escrow", "Not yet stored")
      assert_state(view, "warning", "Recovery key not stored")

      view |> element("#confirm-recovery-key-escrow") |> render_click()
      assert has_element?(view, "#recovery-key-escrow", "Stored off this machine")
      assert has_element?(view, "#back-up-hiab:not([disabled])")
      assert Keys.escrowed?()
    end

    test "and is damaged is another error", %{conn: conn} do
      File.write!(Keys.key_path(), "half a k")
      view = open(conn)

      assert_state(view, "error", "Recovery key unreadable")
      assert has_element?(view, "#recovery-key-problem", "HIAB cannot read a key from it")
      assert has_element?(view, "#generate-recovery-key", "Generate a new key")
    end

    # Another page, or somebody with a shell, can have put another key there since.
    test "is the one that was shown", %{conn: conn} do
      File.rm!(Keys.key_path())
      Keys.ensure!()
      view = open(conn)
      view |> element("#reveal-recovery-key") |> render_click()
      File.rm!(Keys.key_path())
      Keys.ensure!()

      view |> element("#confirm-recovery-key-escrow") |> render_click()
      assert has_element?(view, "#flash-error", "not the recovery key in use any more")
      refute has_element?(view, "#recovery-key-value")
      refute Keys.escrowed?()
    end
  end

  describe "once it can run" do
    setup do
      :ok = Keys.mark_escrowed()
    end

    test "names where the backup goes", %{conn: conn, backup_root: root} do
      view = open(conn)
      assert has_element?(view, "#homelab-data-now .hl-setting-help", root)

      s3 = FakeS3.start!()
      FakeS3.configure!(s3)
      assert conn |> open() |> has_element?("#homelab-data-now", "backups at #{s3.endpoint}")
    end

    test "is protected by a completed backup, with its time", %{conn: conn} do
      backup = run!()
      view = open(conn)

      assert_state(view, "success", "Protected")
      at = DateTime.to_iso8601(backup.completed_at)
      assert has_element?(view, "#homelab-data-last-at[data-at='#{at}']")
      refute has_element?(view, "#homelab-data-failure")
      assert DaisyClasses.find(view |> element("#homelab-data") |> render()) == []
    end

    test "says why the last backup failed, beside the last one that worked", %{conn: conn} do
      worked = run!()
      run!(exit: {1, "pg_dump: error: out of disk\n"})
      view = open(conn)

      assert_state(view, "error", "Last backup failed")
      assert has_element?(view, "#homelab-data-failure", "Dumping HIAB's database failed.")
      assert has_element?(view, "#homelab-data-failure", "out of disk")
      at = DateTime.to_iso8601(worked.completed_at)
      assert has_element?(view, "#homelab-data-last-at[data-at='#{at}']")

      # The page is told, so it follows a later run without being opened again.
      run!()
      assert_state(view, "success", "Protected")
      refute has_element?(view, "#homelab-data-failure")
    end

    test "says when the last backup is not where the next one goes", %{conn: conn} = ctx do
      run!()
      root = Path.join(ctx.base, "elsewhere")
      Settings.set(TargetConfig.settings_keys().root, root)
      view = open_and_look(conn)

      assert_state(view, "warning", "Backup is elsewhere")
      assert has_element?(view, "#homelab-data-shortcoming", ctx.backup_root)

      # The same place under another spelling is the same place.
      Settings.set(TargetConfig.settings_keys().root, ctx.backup_root <> "/")
      assert_state(open_and_look(conn), "success", "Protected")

      FakeS3.start!() |> FakeS3.configure!()
      assert_state(open_and_look(conn), "warning", "Backup is elsewhere")
      run!()
      assert_state(open_and_look(conn), "success", "Protected")
      {:ok, _} = Settings.set(TargetConfig.settings_keys().s3.prefix, "another")
      assert_state(open_and_look(conn), "warning", "Backup is elsewhere")
    end

    # The page looks at the destination once it is open, and shows what the last look found
    # until then.
    defp open_and_look(conn) do
      view = open(conn)
      render_async(view, 2_000)
      view
    end

    test "looks whether the last backup is still there when the page opens", ctx do
      backup = run!()
      File.rm_rf!(Path.join(ctx.backup_root, backup.archive_key))
      view = open(ctx.conn)
      render_async(view)

      assert_state(view, "error", "Backup is gone")
      assert has_element?(view, "#homelab-data-shortcoming", "not at the destination any more")
    end

    test "says when it could not look", ctx do
      run!()
      File.rename!(ctx.backup_root, ctx.backup_root <> ".disk")
      view = open(ctx.conn)
      render_async(view)

      assert_state(view, "warning", "Could not be checked")
      assert has_element?(view, "#homelab-data-shortcoming", "could not look")

      # A disk that is back is looked at when the folder is taken again.
      File.rename!(ctx.backup_root <> ".disk", ctx.backup_root)
      view |> element("#use-backup-folder") |> render_click()
      render_async(view)
      assert_state(view, "success", "Protected")
    end

    test "says that a folder can be lost with the machine", %{conn: conn} do
      assert conn |> open() |> has_element?("#homelab-data-folder", "lost with the machine")

      FakeS3.start!() |> FakeS3.configure!()
      refute conn |> open() |> has_element?("#homelab-data-folder")
    end

    test "says when the last backup is under another key than the confirmed one", ctx do
      run!()
      File.rm!(Keys.key_path())
      Keys.ensure!()
      :ok = Keys.mark_escrowed()
      view = open(ctx.conn)

      assert_state(view, "warning", "Needs another key")
      assert has_element?(view, "#homelab-data-shortcoming", "another recovery key")

      run!()
      assert_state(view, "success", "Protected")
      refute has_element?(view, "#homelab-data-shortcoming")
    end

    test "says when the last backup is more than two days old", %{conn: conn} do
      backup = run!()

      ago = fn hours ->
        at = DateTime.utc_now() |> DateTime.add(-hours, :hour) |> DateTime.truncate(:second)
        backup |> Ecto.Changeset.change(completed_at: at) |> Repo.update!()
      end

      ago.(47)
      assert_state(open(conn), "success", "Protected")

      ago.(49)
      view = open(conn)
      assert_state(view, "error", "Backup is too old")
      assert has_element?(view, "#homelab-data-shortcoming", "more than 48 hours old")

      {:ok, _} = Instance.put_schedule(%{enabled: false})
      assert_state(view, "warning", "Schedule off")
    end

    test "says when the destination can't be used", %{conn: conn} do
      run!()
      Settings.set(TargetConfig.settings_keys().root, "")
      assert_state(open(conn), "error", "Destination not usable")
    end

    test "says so when the schedule is off", %{conn: conn} do
      run!()
      {:ok, _} = Instance.put_schedule(%{enabled: false})
      view = open(conn)

      assert_state(view, "warning", "Schedule off")
      assert has_element?(view, "#homelab-data-next", "None scheduled")
      assert has_element?(view, "#homelab-data-enabled:not([checked])")
    end
  end

  describe "the schedule" do
    setup do
      :ok = Keys.mark_escrowed()
    end

    test "is saved from the page's save bar", %{conn: conn} do
      view = open(conn)
      assert has_element?(view, "#homelab-data-time[data-utc='04:00']")

      params = %{"instance_backup" => %{"enabled" => "true", "time_of_day" => "05:30"}}
      view |> element("#settings-form") |> render_change(params)
      assert has_element?(view, "#settings-savebar", "Time of the backup of HIAB")
      assert Instance.schedule().time_of_day == ~T[04:00:00]

      view |> element("#settings-form") |> render_submit(params)
      assert Instance.schedule().time_of_day == ~T[05:30:00]
      assert has_element?(view, "#homelab-data-time[data-utc='05:30']")
      assert has_element?(view, "#homelab-data-next-at[data-at*='T05:30:00Z']")
      refute has_element?(view, "#settings-savebar", "Time of the backup of HIAB")
    end

    test "is turned off there too, and a cleared time keeps the saved one", %{conn: conn} do
      view = open(conn)
      params = %{"instance_backup" => %{"enabled" => "false", "time_of_day" => ""}}
      view |> element("#settings-form") |> render_submit(params)

      assert %{enabled: false, time_of_day: ~T[04:00:00]} = Instance.schedule()
      assert has_element?(view, "#homelab-data-next", "None scheduled")
    end

    test "refuses a time that is not one, and keeps what was typed", %{conn: conn} do
      view = open(conn)
      params = %{"instance_backup" => %{"enabled" => "true", "time_of_day" => "25:99"}}
      view |> element("#settings-form") |> render_submit(params)

      assert has_element?(view, "#flash-error", "The schedule was not saved")
      assert has_element?(view, "#homelab-data-time[data-utc='25:99']")
      assert Instance.schedule().time_of_day == ~T[04:00:00]
    end

    test "is left alone by a save of something else", %{conn: conn, base: base} do
      view = open(conn)
      root = Path.join(base, "elsewhere")

      view
      |> element("#settings-form")
      |> render_submit(%{"target" => %{"kind" => "local_disk", "root" => root}})

      assert Settings.get(TargetConfig.settings_keys().root) == root
      assert has_element?(view, "#homelab-data-now .hl-setting-help", root)
      assert Instance.schedule().enabled
    end
  end

  describe "Back up now" do
    setup do
      :ok = Keys.mark_escrowed()
      DumpDaemon.use!("a dump")
      :ok
    end

    test "runs a backup, and the button follows it", %{conn: conn} do
      test = self()

      DumpDaemon.put(
        during: fn ->
          send(test, {:dumping, self()})

          receive do
            :go -> :ok
          end
        end
      )

      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      view = open(conn)
      view |> element("#back-up-hiab") |> render_click()

      assert_receive {:dumping, run}, 5_000
      _ = :sys.get_state(view.pid)
      assert has_element?(view, "#back-up-hiab[disabled]", "Backing up…")

      ref = Process.monitor(run)
      send(run, :go)
      assert_receive {:DOWN, ^ref, :process, ^run, _}, 5_000
      _ = :sys.get_state(BackupScheduler)

      assert has_element?(view, "#back-up-hiab:not([disabled])", "Back up now")
      assert_state(view, "success", "Protected")
      assert %Backup{status: :completed, trigger: :manual} = Repo.one(Backup)
    end

    test "says why when it can't be asked for any more", %{conn: conn} do
      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      view = open(conn)
      BackupTarget.unconfigure()
      view |> element("#back-up-hiab") |> render_click()

      assert has_element?(view, "#flash-error", "No backup destination is configured")
      assert Repo.all(Backup) == []
    end
  end
end
