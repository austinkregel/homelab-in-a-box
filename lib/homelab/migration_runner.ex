defmodule Homelab.MigrationRunner do
  @moduledoc """
  Runs Ecto migrations synchronously as a supervision tree child.

  Placed between Repo and ServicesSupervisor in the boot order so that
  all tables exist before any service GenServer queries the database.
  Returns `:ignore` after completion — no long-lived process needed.
  """

  require Logger

  def start_link(_opts) do
    if Application.get_env(:homelab, :bootstrap, false) do
      Homelab.Bootstrap.run_migrations()
    else
      Homelab.Bootstrap.maybe_seed_from_env()
    end

    # Tables now exist — record which orchestrator this host is actually running if
    # nothing is stored yet, BEFORE any service reads it.
    :ok = ensure_orchestrator_recorded()

    # Tables now exist — warm the settings ETS cache so cache-only reads
    # (e.g. storage roots) see DB-persisted overrides after a restart.
    :ok = warm_settings_cache()

    :ignore
  end

  # An explicit application-env orchestrator (tests inject a mock) is authoritative
  # and takes precedence over Settings anyway, so there is nothing to record.
  #
  # Both steps raise rather than return an error: this runs inside the supervisor's
  # start, and a raise there stops the application with the message below.
  defp ensure_orchestrator_recorded do
    if is_nil(Application.get_env(:homelab, :orchestrator)) do
      Homelab.Bootstrap.backfill_orchestrator()
    end

    :ok
  rescue
    error ->
      reraise RuntimeError,
              [
                message: """
                Could not record which orchestrator this host runs: #{Exception.message(error)}

                With none recorded, the setup wizard offers Docker Engine even on a Swarm \
                manager, and saving it would disown the Swarm services this host runs, so the \
                app stops here. Check that the database is reachable and migrated, then start \
                the app again.
                """
              ],
              __STACKTRACE__
  end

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
