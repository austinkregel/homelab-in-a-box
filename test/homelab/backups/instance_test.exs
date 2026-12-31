defmodule Homelab.Backups.InstanceTest do
  @moduledoc """
  Backing up HIAB itself: what is stored, what opens it, and what happens when it fails.

  The archive engine and the destination are real. The container the dump runs in is
  `Homelab.DumpDaemon`; `Homelab.Backups.InstanceDaemonTest` runs real ones.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{Archive, Instance, Keys, TargetConfig}
  alias Homelab.Backups.Instance.{Backup, Bundle, Database}
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.FakeS3
  alias Homelab.Notifications.Notification
  alias Homelab.Services.ActivityLog
  alias Homelab.Settings

  @moduletag :capture_log

  @dump String.duplicate("a dump of a database, with bytes \0 of every kind ", 4_000)

  setup do
    target = BackupTarget.configure_local(daemon: false)
    DumpDaemon.use!(@dump)
    :ok = Keys.mark_escrowed()
    on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})

    Map.put(target, :config, %{root: target.backup_root})
  end

  defp run! do
    {:ok, backup} = Instance.request_backup()
    {:ok, running} = Instance.start_run(backup)
    {:ok, ended} = Instance.run(running)
    ended
  end

  defp recovery_key do
    {:ok, key} = Keys.read()
    key
  end

  defp stored_files(root),
    do: root |> Path.join("*/**") |> Path.wildcard() |> Enum.filter(&File.regular?/1)

  describe "a completed backup" do
    test "holds the dump, the key the database's passwords need, and what made it", %{
      config: config
    } do
      backup = run!()

      assert %Backup{status: :completed, target_kind: "local_disk", helper_id: nil} = backup
      assert backup.completed_at
      assert backup.size_bytes > byte_size(@dump)

      {:ok, chunks} =
        Archive.read(backup.manifest, LocalDisk, config, master_key: Keys.bundle_key())

      assert {:ok, %{about: about, secret_key_base: secret, head_bytes: head}} =
               Bundle.read(chunks)

      assert secret == Application.fetch_env!(:homelab, HomelabWeb.Endpoint)[:secret_key_base]
      assert about["hiab_version"] == to_string(Application.spec(:homelab, :vsn))
      assert about["migrations"] == Repo |> Ecto.Migrator.migrated_versions() |> Enum.sort()

      assert %{rows: [[major]]} =
               Repo.query!("SELECT current_setting('server_version_num')::int / 10000")

      assert about["postgres_major"] == major

      tar = chunks |> Bundle.dump_tar(head) |> Enum.join()
      assert :erl_tar.extract({:binary, tar}, [:memory]) == {:ok, [{~c"database.dump", @dump}]}
    end

    test "is found and opened from the destination and the recovery key alone", %{config: config} do
      backup = run!()
      {:ok, key} = Keys.read()
      Repo.delete_all(Backup)

      assert {:ok, [manifest]} = Instance.stored(LocalDisk, config, recovery_key())
      assert manifest["key"] == backup.archive_key
      assert manifest["hiab_version"]
      assert {:ok, _, 0} = DateTime.from_iso8601(manifest["created_at"])
      assert :ok = Archive.verify(manifest, LocalDisk, config, master_key: Keys.bundle_key(key))

      other = Keys.bundle_key(:crypto.strong_rand_bytes(32))

      assert {:error, :key_mismatch} =
               Archive.verify(manifest, LocalDisk, config, master_key: other)
    end

    test "is not sealed with the key the apps' backups are", %{config: config} do
      backup = run!()

      assert {:error, :key_mismatch} =
               Archive.verify(backup.manifest, LocalDisk, config,
                 master_key: Keys.backup_master_key()
               )
    end

    test "is in small frames, whatever the size of an app's" do
      assert run!().manifest["frame_size"] == 8 * 1024 * 1024
    end

    test "says so on the feed, and tells no administrator" do
      insert(:user, role: :admin)
      %{id: id} = run!()

      assert %{message: "Backup of HIAB completed"} =
               Enum.find(ActivityLog.recent(), &(&1.metadata[:instance_backup_id] == id))

      assert Repo.aggregate(Notification, :count) == 0
    end

    test "goes to S3, with its manifest beside it" do
      s3 = FakeS3.start!()
      FakeS3.configure!(s3)

      %{status: :completed, target_kind: "s3", archive_key: key} = run!()

      assert FakeS3.keys(s3) == ["hiab/#{key}", "hiab/#{key}.manifest"]

      assert {:ok, [%{"key" => ^key} = manifest]} =
               Instance.stored(Backups.Targets.S3, s3, recovery_key())

      assert :ok = Archive.verify(manifest, Backups.Targets.S3, s3, master_key: Keys.bundle_key())
    end

    # Nobody can wait hours for these on the day the machine is lost.
    test "is never put in storage that has to be thawed first" do
      s3 = FakeS3.start!()
      FakeS3.configure!(Map.put(s3, :storage_class, "DEEP_ARCHIVE"))

      %{status: :completed, archive_key: key} = run!()

      assert FakeS3.classes(s3) == %{"hiab/#{key}" => nil, "hiab/#{key}.manifest" => nil}
    end
  end

  describe "the container the dump runs in" do
    test "has the server's own version, and the password only in a file" do
      config = Repo.config()
      secret = "p:a\\ss"
      Application.put_env(:homelab, Repo, Keyword.put(config, :password, secret))
      on_exit(fn -> Application.put_env(:homelab, Repo, config) end)

      %{manifest: _} = run!()
      body = DumpDaemon.body()

      %{rows: [[major]]} =
        Repo.query!("SELECT current_setting('server_version_num')::int / 10000")

      assert body["Image"] == "postgres:#{major}-alpine"

      refute inspect(body) =~ "p:a"
      refute DumpDaemon.script() =~ "p:a"
      assert DumpDaemon.files()["hiab/pgpass"] == "*:*:*:*:p\\:a\\\\ss\n"

      assert "PGHOST=#{config[:hostname]}" in body["Env"]
      assert "PGPORT=#{config[:port]}" in body["Env"]
      assert "PGUSER=#{config[:username]}" in body["Env"]
      assert "PGDATABASE=#{config[:database]}" in body["Env"]
      assert "PGSSLMODE=disable" in body["Env"]
    end

    test "names each of HIAB's own tables, and leaves out the metric samples" do
      Repo.query!("CREATE TABLE recipes (id int)")
      run!()

      dumped =
        for [_, table] <- Regex.scan(~r/--table='public\."(\w+)"'/, DumpDaemon.script()),
            do: table

      assert dumped == Database.tables() -- ["recipes"]
      assert DumpDaemon.script() =~ "--exclude-table-data=public.metric_samples "
    end

    # A table without a schema of HIAB's would be in no backup.
    test "knows every table that HIAB's migrations make" do
      assert Database.tables() -- Database.own_table_names() == []
    end

    test "verifies a TLS server the way HIAB does" do
      config = Repo.config()
      Application.put_env(:homelab, Repo, Keyword.put(config, :ssl, true))
      on_exit(fn -> Application.put_env(:homelab, Repo, config) end)

      run!()

      assert "PGSSLMODE=verify-full" in DumpDaemon.body()["Env"]
      assert "PGSSLROOTCERT=/hiab/authorities.pem" in DumpDaemon.body()["Env"]

      sent = :public_key.pem_decode(DumpDaemon.files()["hiab/authorities.pem"])
      trusted = for {:cert, der, _} <- :public_key.cacerts_get(), do: der
      assert Enum.map(sent, &elem(&1, 1)) == trusted
    end

    test "shares HIAB's own network, or the host's when HIAB is not in a container" do
      run!()
      assert DumpDaemon.body()["HostConfig"]["NetworkMode"] == "host"

      containerized!(String.duplicate("ab12", 3))
      mount_root!()
      run!()
      assert DumpDaemon.body()["HostConfig"]["NetworkMode"] == "container:ab12ab12ab12"
    end

    test "is not made when HIAB cannot tell which container it is" do
      containerized!("a-name")
      mount_root!()

      assert %{status: :failed, error_message: message} = run!()
      assert message =~ "which container it runs in"
      assert DumpDaemon.body() == nil
    end

    test "is on the backup's row while it is there, and gone after" do
      test = self()
      DumpDaemon.put(during: fn -> send(test, {:helper, Repo.one(Backup).helper_id}) end)

      assert run!().helper_id == nil
      assert_received {:helper, "dump-helper"}
      assert Repo.one(Backup).helper_id == nil
      assert DumpDaemon.removed() == 1
    end

    test "is removed before the next backup when it could not be after this one" do
      DumpDaemon.put(remove: {:error, {:http_error, 500, %{}}})
      %{id: id, status: :completed} = run!()
      assert Repo.get(Backup, id).helper_id == "dump-helper"

      DumpDaemon.put(remove: :ok)
      run!()
      assert Repo.get(Backup, id).helper_id == nil
      assert DumpDaemon.removed() == 2
    end

    defp containerized!(hostname) do
      previous = System.get_env("HOSTNAME")
      System.put_env("HOSTNAME", hostname)
      Application.put_env(:homelab, :containerized, true)

      on_exit(fn ->
        Application.delete_env(:homelab, :containerized)
        if previous, do: System.put_env("HOSTNAME", previous), else: System.delete_env("HOSTNAME")
      end)
    end

    # In a container HIAB refuses a backup root that nothing is mounted at. /dev/shm is
    # memory and / is the container's own, so S3 stands in for a root that is kept.
    defp mount_root!, do: FakeS3.start!() |> FakeS3.configure!()
  end

  describe "a backup that fails" do
    setup do
      %{admin: insert(:user, role: :admin)}
    end

    test "says what pg_dump said, tells every administrator, and stores nothing", ctx do
      insert(:user, role: :member)
      DumpDaemon.put(exit: {1, "pg_dump: error: server closed the connection\n"})

      assert %{status: :failed, archive_key: nil, error_message: message} = run!()
      assert message =~ "Dumping HIAB's database failed."
      assert message =~ "pg_dump: error: server closed the connection"

      assert [notification] = Repo.all(Notification)
      assert notification.user_id == ctx.admin.id
      assert notification.title == "Backup failed: HIAB"
      assert notification.link == "/settings?section=backups"
      assert Enum.any?(ActivityLog.recent(), &(&1.message =~ "Backup of HIAB failed: Dumping"))

      assert stored_files(ctx.backup_root) == []
      assert DumpDaemon.removed() == 1
    end

    test "because the daemon stopped sending the dump stores nothing", ctx do
      DumpDaemon.put(cut: 1024)

      assert %{status: :failed, error_message: message} = run!()
      assert message =~ "Docker stopped sending the database dump part way through."
      assert stored_files(ctx.backup_root) == []
      assert DumpDaemon.removed() == 1
    end

    test "because its manifest was refused takes the archive away again" do
      s3 = FakeS3.start!()
      FakeS3.configure!(s3)
      FakeS3.refuse(s3, &(&1 != "DELETE" and String.ends_with?(&2, ".manifest")))

      assert %{status: :failed, archive_key: nil} = run!()
      assert FakeS3.keys(s3) == []
    end

    test "because the image cannot be pulled names the image" do
      DumpDaemon.put(image: {:error, {:http_error, 500, %{}}})

      assert %{status: :failed, error_message: message} = run!()
      assert message =~ ~r/could not pull postgres:\d+-alpine/
    end
  end

  describe "asking for a backup" do
    test "is refused until there is a destination and a stored recovery key" do
      :ok = Settings.delete("backup_recovery_key_escrowed")
      assert Instance.ready() == {:error, :recovery_key_not_stored}
      assert Instance.request_backup() == {:error, :recovery_key_not_stored}

      BackupTarget.unconfigure()
      assert Instance.ready() == {:error, :no_target_configured}
      assert Instance.request_backup() == {:error, :no_target_configured}
    end

    # A destination that was chosen and is broken has to fail a run, not quietly stop them.
    test "is taken with a destination that is incomplete, so the run says what is missing" do
      Settings.set(TargetConfig.settings_keys().root, "")

      assert Instance.ready() == :ok
      assert %{status: :failed, error_message: message} = run!()
      assert message =~ "Still missing: backup_root"
    end

    test "is refused while one is waiting or running" do
      {:ok, backup} = Instance.request_backup()
      assert Instance.request_backup() == {:error, :in_flight}

      {:ok, running} = Instance.start_run(backup)
      assert Instance.start_run(backup) == {:error, :not_pending}
      assert Instance.request_backup() == {:error, :in_flight}

      {:ok, _} = Instance.run(running)
      assert {:ok, _} = Instance.request_backup()
    end

    test "is announced at each step" do
      Phoenix.PubSub.subscribe(Homelab.PubSub, Instance.topic())

      {:ok, backup} = Instance.request_backup()
      assert_received :instance_backup_changed
      {:ok, running} = Instance.start_run(backup)
      assert_received :instance_backup_changed
      Instance.run(running)
      assert_received :instance_backup_changed
    end
  end

  test "a run that finished is counted with the apps'" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:homelab, :backup, :finished]])
    run!()
    assert_received {[:homelab, :backup, :finished], ^ref, %{count: 1}, %{status: :completed}}

    DumpDaemon.put(exit: {1, "no\n"})
    run!()
    assert_received {[:homelab, :backup, :finished], ^ref, %{count: 1}, %{status: :failed}}
  end

  describe "a manifest at the destination that cannot be read" do
    test "is named, and hides none of the others", %{config: config, backup_root: root} do
      %{archive_key: key} = run!()
      damaged = "_homelab/20200101T000000Z-1"

      for {name, bytes} <- [{damaged, "an archive"}, {damaged <> ".manifest", "not json"}] do
        frames = Path.join([root, name, "frames"])
        File.mkdir_p!(frames)
        File.write!(Path.join(frames, "00000000"), bytes)
      end

      assert {:ok, [%{"key" => ^key}, {:unreadable, ^damaged, {:manifest_damaged, _}}]} =
               Instance.stored(LocalDisk, config, recovery_key())
    end
  end

  describe "Backups.repo_snapshots/0" do
    test "lists HIAB's archives as its own, once each, and no app's leftovers" do
      %{archive_key: key} = run!()

      assert {:ok, [%{key: ^key, state: :instance, bytes: bytes}]} = Backups.repo_snapshots()
      assert bytes > 0
    end

    test "still marks an app's archive with no deployment", %{backup_root: root} do
      run!()
      File.mkdir_p!(Path.join([root, "gone", "20200101T000000Z-1", "frames"]))

      assert {:ok, snapshots} = Backups.repo_snapshots()
      assert Enum.map(snapshots, & &1.state) == [:instance, :orphaned]
    end
  end
end
