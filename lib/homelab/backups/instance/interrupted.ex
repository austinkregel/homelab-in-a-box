defmodule Homelab.Backups.Instance.Interrupted do
  @moduledoc """
  What a restore of HIAB itself, or a dump of its database, leaves when it is killed.

  The SQL runs in a helper container (`Homelab.Backups.Instance.PostgresTools`) on the
  network of the one that was killed. The helper lives on without a network, and the server
  waits for it: its session keeps its locks, and a migration waits for those. The helper
  also holds a copy of the database, and its password.

  Each says whose it is, the session by its `application_name` and the container by its
  labels, so only those are ended. The restore command has a connection of its own under
  another name for as long as it lives, which tells a restore that was cut off from one
  that is going on.

  A restore first empties the database and then fills it. In between, the database has one
  table, which says so (`Homelab.Backups.Instance.Database.restore_marker/0`).
  """

  alias Homelab.Backups.Instance.{Database, PostgresTools}
  alias Homelab.Repo

  require Logger

  @restore "instance-restore"
  @dump "instance-backup"
  @command "homelab-restore-command"

  # Without these the server keeps the connection of a command whose machine lost its
  # network for hours, and would take it for one that is alive.
  @notice_when_gone """
  SELECT set_config('tcp_keepalives_idle', '10', false),
         set_config('tcp_keepalives_interval', '5', false),
         set_config('tcp_keepalives_count', '3', false)
  """

  @doc """
  Starts the Repo for the restore command, with one connection: any other is somebody using
  the database.
  """
  def start_command_repo do
    Repo.start_link(
      pool_size: 1,
      log: false,
      parameters: [application_name: @command],
      after_connect: {Postgrex, :query!, [@notice_when_gone, []]}
    )
  end

  @doc """
  Ends a restore that was cut off, for the command that is about to run another.
  `:restore_running` when one is going on.
  """
  @spec end_restore() :: :ok | {:error, term()}
  def end_restore do
    with :ok <- none_running(),
         :ok <- PostgresTools.remove_left(@restore),
         do: Database.end_sessions(PostgresTools.application_name(@restore))
  end

  @doc """
  For a start of HIAB, before it reads or migrates its database: ends what was cut off.

  Raises when a restore is going on, and when one has emptied the database and not filled
  it. HIAB would take that for a new install.
  """
  @spec settle!() :: :ok
  def settle! do
    if none_running() != :ok, do: raise(running_message())

    :ok = remove_left()

    for purpose <- [@restore, @dump],
        {:error, reason} <- [Database.end_sessions(PostgresTools.application_name(purpose))],
        do: raise(stuck_message(reason))

    if Database.restore_unfinished?(), do: raise(unfinished_message())
    :ok
  end

  defp none_running,
    do: if(Database.sessions(@command) == [], do: :ok, else: {:error, :restore_running})

  # A container without its session is in nobody's way, so HIAB starts.
  defp remove_left do
    with :ok <- PostgresTools.remove_left(@restore),
         :ok <- PostgresTools.remove_left(@dump) do
      :ok
    else
      {:error, reason} ->
        Logger.error(
          "Could not find or remove the containers that a restore or backup of HIAB left when " <>
            "it was cut off. Each has a copy of the database in it. The next start tries " <>
            "again. #{inspect(reason)}"
        )
    end
  end

  defp running_message do
    """
    A backup of HIAB is being restored into this database.

    Start the app again when the restore has ended. If it was only just cut off, that takes \
    a minute.
    """
  end

  defp stuck_message(reason) do
    """
    A restore or backup of HIAB's database was cut off, and its session at the database \
    server could not be ended: #{inspect(reason)}

    It can hold locks that the app would wait for without end, so the app stops here. \
    Restart the database server, then start the app again.
    """
  end

  defp unfinished_message do
    """
    A restore of HIAB was not finished, so this database is empty and the app does not \
    start on it.

    Run the restore again. It goes on from here:

        docker compose -f docker-compose.prod.yml run --rm homelab \\
          eval 'Homelab.Release.Restore.run()'

    To start with an empty HIAB instead, give it a new database: "To empty the database \
    HIAB runs" in docs/operations.md.
    """
  end
end
