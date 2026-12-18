defmodule Homelab.MigrationRunner do
  @moduledoc """
  Runs Ecto migrations synchronously as a supervision tree child.

  Placed between Repo and ServicesSupervisor in the boot order so that
  all tables exist before any service GenServer queries the database.
  Returns `:ignore` after completion — no long-lived process needed.
  """

  require Logger

  # `:migrate` is the function that migrates and seeds, returning what the seed returns.
  # The supervisor passes no options, so a boot always migrates.
  def start_link(opts) do
    migrate = Keyword.get(opts, :migrate, &Homelab.Bootstrap.run_migrations/0)

    :ok = ensure_seeded(migrate.())

    # Tables now exist — record which orchestrator this host is actually running if
    # nothing is stored yet, and make sure what is stored names a driver, BEFORE any
    # service reads it.
    :ok = ensure_orchestrator_recorded()

    # Tables now exist — warm the settings ETS cache so cache-only reads
    # (e.g. storage roots) see DB-persisted overrides after a restart.
    :ok = warm_settings_cache()

    :ignore
  end

  # Every step raises rather than returns an error: this runs inside the supervisor's
  # start, and a raise there stops the application with the message below.
  defp ensure_seeded(:ok), do: :ok

  defp ensure_seeded(
         {:error, {:not_seeded, "orchestrator", env_key, {:unknown_orchestrator, value, valid}}}
       ) do
    raise """
    #{env_key} is #{inspect(value)}, which names no orchestrator; the orchestrators are \
    #{Enum.join(valid, ", ")}.

    Set it to one of them, or leave it unset to record the one the Docker daemon runs, \
    then start the app again.
    """
  end

  defp ensure_seeded({:error, {:not_seeded, setting_key, env_key, reason}}),
    do: raise(not_seeded_message("Could not seed #{setting_key} from #{env_key}", reason))

  defp ensure_seeded({:error, {:default_space_not_created, reason}}),
    do: raise(not_seeded_message(~s(Could not create the default "development" space), reason))

  defp ensure_seeded({:error, {:setup_not_marked_complete, reason}}),
    do: raise(not_seeded_message("Could not mark setup complete", reason))

  defp not_seeded_message(what, reason) do
    """
    #{what}: #{describe(reason)}

    HOMELAB_SEED_SETUP is true, and starting with part of the seed missing would run the \
    app on values nobody chose, so the app stops here. Check that the database is \
    reachable and migrated, then start the app again.
    """
  end

  # An explicit application-env orchestrator (tests inject a mock) is authoritative
  # and takes precedence over Settings anyway, so there is nothing to record.
  defp ensure_orchestrator_recorded do
    if is_nil(Application.get_env(:homelab, :orchestrator)) do
      case backfill_orchestrator() do
        :ok ->
          :ok

        {:error, {:daemon_unanswered, reason}} ->
          raise daemon_unanswered_message(reason)

        {:error, {:not_recorded, reason}} ->
          raise not_recorded_message(describe(reason))

        {:error, {:unknown_recorded, recorded, valid}} ->
          raise unknown_recorded_message(recorded, valid, "HOMELAB_ORCHESTRATOR is not set.")

        {:error, {:unknown_env, recorded, value, valid}} ->
          raise unknown_recorded_message(
                  recorded,
                  valid,
                  "HOMELAB_ORCHESTRATOR is #{inspect(value)}, which names none of them either."
                )
      end
    end

    :ok
  end

  defp backfill_orchestrator do
    Homelab.Bootstrap.backfill_orchestrator()
  rescue
    error ->
      reraise RuntimeError,
              [message: not_recorded_message(Exception.message(error))],
              __STACKTRACE__
  end

  defp daemon_unanswered_message(reason) do
    """
    Could not tell which orchestrator this host runs: asking the Docker daemon whether \
    it is a Swarm manager failed: #{inspect(reason)}

    No orchestrator is recorded yet, and recording Docker Engine without the daemon's \
    answer would disown the Swarm services on a Swarm manager, so the app stops here. \
    Check that the Docker daemon is reachable at DOCKER_SOCKET, then start the app again.
    """
  end

  defp not_recorded_message(reason) do
    """
    Could not record which orchestrator this host runs: #{reason}

    Without a record, the orchestrator in effect would follow the daemon's swarm state \
    from one start to the next, and a change there would disown the workloads the other \
    orchestrator runs, so the app stops here. Check that the database is reachable and \
    migrated, then start the app again.
    """
  end

  defp unknown_recorded_message(recorded, valid, env) do
    """
    The recorded orchestrator #{inspect(recorded)} names no driver; the orchestrators are \
    #{Enum.join(valid, ", ")}. #{env}

    Every deploy needs to know which one this host runs, and the app will not guess, so \
    it stops here. Set HOMELAB_ORCHESTRATOR to the one this host runs and start the app \
    again: a set HOMELAB_ORCHESTRATOR replaces a recorded orchestrator that names no driver.
    """
  end

  defp describe(%Ecto.Changeset{} = changeset), do: Homelab.ChangesetErrors.to_sentence(changeset)
  defp describe(reason), do: inspect(reason)

  defp warm_settings_cache do
    Homelab.Settings.warm_cache()
  rescue
    error ->
      reraise RuntimeError,
              [
                message: """
                Could not load the saved Settings at boot: #{Exception.message(error)}

                Some settings, such as the managed and adoption roots and the TLS and ACME \
                settings, are read from this cache only. Starting without it would run them \
                on their defaults instead of the saved values, so the app stops here. Check \
                that the database is reachable and migrated, then start the app again.
                """
              ],
              __STACKTRACE__
  end

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :temporary
    }
  end
end
