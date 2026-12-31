defmodule Homelab.Backups.InstanceDaemonTest do
  @moduledoc """
  Dumping real databases with real `pg_dump`s on a real daemon (`:integration`; see
  `Homelab.SwarmTestDaemon`): each kind of server HIAB's own database can be on.
  """
  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag timeout: 300_000

  import Homelab.Factory

  alias Homelab.Backups.{Archive, Instance, Keys}
  alias Homelab.Backups.Instance.{Bundle, Database, PostgresTools}
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.BackupTarget
  alias Homelab.DaemonPostgres
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.SwarmTestDaemon

  setup do
    SwarmTestDaemon.use!(global: true)
    target = BackupTarget.configure_local(daemon: false)
    :ok = Keys.mark_escrowed()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
    %{config: %{root: target.backup_root}}
  end

  defp back_up! do
    {:ok, backup} = Instance.request_backup()
    {:ok, running} = Instance.start_run(backup)
    {:ok, ended} = Instance.run(running)
    assert %{status: :completed, error_message: nil} = ended
    ended
  end

  # The backup's dump as SQL, by the server's own version of pg_restore.
  defp sql!(backup, config, server) do
    {:ok, chunks} =
      Archive.read(backup.manifest, LocalDisk, config, master_key: Keys.bundle_key())

    {:ok, %{about: about, head_bytes: head}} = Bundle.read(chunks)

    {:ok, id} =
      HelperContainer.create_from(%{
        "Image" => PostgresTools.image(server),
        "Entrypoint" => ["/bin/sh", "/hiab-step.sh"],
        "Tty" => true
      })

    assert :ok =
             Client.put_stream(
               "/containers/#{id}/archive?path=/tmp",
               Bundle.dump_tar(chunks, head)
             )

    assert {:ok, sql} = HelperContainer.run(id, "pg_restore --file=- /tmp/database.dump")
    :ok = HelperContainer.remove(id)
    {about, sql}
  end

  defp helpers! do
    filters = URI.encode_www_form(~s({"label":["homelab.helper=instance-backup"]}))
    {:ok, containers} = Client.get("/containers/json?all=true&filters=#{filters}")
    containers
  end

  defp insert_metric!(value) do
    Repo.query!(
      "INSERT INTO metric_samples (recorded_at, source, metric, value) VALUES (now(), 'host', 'cpu', $1)",
      [value]
    )
  end

  test "TimescaleDB, as HIAB runs it, without a single metric sample", %{config: config} do
    DaemonPostgres.timescaledb()
    |> DaemonPostgres.start!()
    |> DaemonPostgres.use!()
    |> DaemonPostgres.migrate!()

    insert(:tenant, name: "Orchard")
    insert_metric!(4242.125)
    assert %{rows: [[1]]} = Repo.query!("SELECT count(*) FROM timescaledb_information.chunks")

    {about, sql} = back_up!() |> sql!(config, 17)

    assert about["postgres_major"] == 17
    assert sql =~ "Orchard"
    assert sql =~ "metric_samples"
    refute sql =~ "4242.125"
    assert helpers!() == []
  end

  test "an operator's older Postgres, as a user who is not a superuser", %{config: config} do
    server = DaemonPostgres.start!("postgres:16-alpine")

    DaemonPostgres.query!(server, [
      "CREATE ROLE plain LOGIN PASSWORD 'plain'",
      "CREATE DATABASE plain OWNER plain"
    ])

    server
    |> Keyword.merge(username: "plain", password: "plain", database: "plain")
    |> DaemonPostgres.use!()
    |> DaemonPostgres.migrate!()

    insert(:tenant, name: "Orchard")
    insert_metric!(4242.125)

    {about, sql} = back_up!() |> sql!(config, 16)

    assert about["postgres_major"] == 16
    assert sql =~ "Orchard"
    refute sql =~ "4242.125"
  end

  # Tables of another application in the same database: in a schema HIAB's user cannot
  # read, and in `public`, with an extension that only a superuser can create.
  test "a database that is shared with another application, without what is not HIAB's", ctx do
    server = DaemonPostgres.start!("postgres:17-alpine")

    DaemonPostgres.query!(server, [
      "CREATE ROLE plain LOGIN PASSWORD 'plain'",
      "CREATE ROLE shop",
      "CREATE DATABASE plain OWNER plain"
    ])

    DaemonPostgres.query!(Keyword.put(server, :database, "plain"), [
      "CREATE EXTENSION pageinspect",
      "CREATE SCHEMA shop AUTHORIZATION shop",
      "CREATE TABLE shop.orders (note text)",
      "INSERT INTO shop.orders VALUES ('six hedgehogs')",
      "REVOKE ALL ON SCHEMA shop FROM PUBLIC",
      "CREATE TABLE public.recipes (note text)",
      "INSERT INTO public.recipes VALUES ('hedgehog soup')"
    ])

    server
    |> Keyword.merge(username: "plain", password: "plain", database: "plain")
    |> DaemonPostgres.use!()
    |> DaemonPostgres.migrate!()

    insert(:tenant, name: "Orchard")
    {_about, sql} = back_up!() |> sql!(ctx.config, 17)

    assert sql =~ "Orchard"
    refute sql =~ "hedgehog"
    refute sql =~ "shop"
    refute sql =~ "recipes"
    refute sql =~ "EXTENSION"

    made = for [_, table] <- Regex.scan(~r/^CREATE TABLE public\.(\w+)/m, sql), do: table
    assert Enum.sort(made) == Database.tables() -- ["recipes"]
  end

  describe "over TLS" do
    # The name on the certificate is the one a helper on the daemon host's network uses.
    setup do
      name = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}
      key = {:rsa, 2048, 65_537}

      %{server_config: served, client_config: trusting} =
        :public_key.pkix_test_data(%{
          server_chain: %{
            root: [key: key, digest: :sha256],
            intermediates: [],
            peer: [key: key, digest: :sha256, extensions: [name]]
          },
          client_chain: %{
            root: [key: key, digest: :sha256],
            intermediates: [],
            peer: [key: key, digest: :sha256]
          }
        })

      {type, der} = served[:key]

      server =
        DaemonPostgres.start!("postgres:17-alpine",
          tls: {
            pem(:Certificate, served[:cert]),
            pem(type, der)
          }
        )

      DaemonPostgres.query!(
        Keyword.put(server, :ssl, verify: :verify_none),
        "CREATE TABLE schema_migrations (version bigint)"
      )

      authorities = Enum.map_join(trusting[:cacerts], &pem(:Certificate, &1))
      %{connection: connection(server), authorities: authorities}
    end

    defp pem(type, der), do: :public_key.pem_encode([{type, der, :not_encrypted}])

    defp connection(server) do
      %{
        host: "localhost",
        port: server[:port],
        user: server[:username],
        database: server[:database],
        password: server[:password],
        tls?: true
      }
    end

    defp trust!(authorities) do
      path = Path.join(System.tmp_dir!(), "hiab-ca-#{System.unique_integer([:positive])}.pem")
      File.write!(path, authorities)
      :ok = :public_key.cacerts_load(path)

      on_exit(fn ->
        File.rm!(path)
        :public_key.cacerts_clear()
      end)
    end

    defp dump(connection) do
      {:ok, helper} = PostgresTools.create(connection, 17, "instance-backup")
      result = PostgresTools.dump(helper, ["schema_migrations"])
      :ok = HelperContainer.remove(helper)
      result
    end

    test "a server whose certificate this machine trusts is dumped", ctx do
      trust!(ctx.authorities)
      assert dump(ctx.connection) == :ok
    end

    test "one it does not trust is refused, and so is one with another name", ctx do
      assert {:error, {:dump_failed, {:helper_failed, 1, output}}} = dump(ctx.connection)
      assert output =~ "certificate verify failed"

      trust!(ctx.authorities)

      assert {:error, {:dump_failed, {:helper_failed, 1, output}}} =
               dump(%{ctx.connection | host: "127.0.0.1"})

      assert output =~ "does not match host name"
    end
  end
end
