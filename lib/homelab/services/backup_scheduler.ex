defmodule Homelab.Services.BackupScheduler do
  @moduledoc """
  Periodically queues a run for each backup schedule whose daily slot has come (see
  `Homelab.Backups.take_due_schedules/1`), then checks for due backup jobs and runs each
  one as a task under `Homelab.Backups.RunSupervisor`, watching it until it ends.

  The scheduler is what knows a run ended without recording an outcome. A run tells it
  when it has started its job. A run that started its job and exits abnormally is failed
  here with its exit reason, or, when it had already recorded its outcome and crashed
  announcing it, or its job was deleted (with its deployment), reported on the activity
  feed. A run that exits abnormally before
  starting its job is reported on the feed and its job left alone. A run that was
  in flight when the scheduler (and with it every run, see
  `Homelab.Services.BackupSupervisor`) went down is failed when the scheduler starts
  again. Without both failures, the job stayed `:running` forever and "Back up now"
  stayed disabled with it.
  """

  use GenServer
  require Logger

  alias Homelab.Backups

  @default_interval :timer.minutes(5)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def status do
    GenServer.call(__MODULE__, :status)
  end

  def check_now do
    GenServer.cast(__MODULE__, :check_now)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @default_interval)
    enabled = Keyword.get(opts, :enabled, true)

    # No run can be in flight here. Runs are tasks under `Homelab.Backups.RunSupervisor`,
    # which `Homelab.Services.BackupSupervisor` takes down and restarts with this process
    # (one_for_all), and nothing but this process starts them. So a job still `:running`
    # belongs to a run that died with the previous scheduler or the previous VM.
    #
    # That holds on ONE node. HIAB runs as one: `DNSCluster` (application.ex:21) is
    # Phoenix's generated default, and DNS_CLUSTER_QUERY (config/runtime.exs:163) is
    # neither documented nor set by docker-compose.prod.yml or build_from_scratch.sh.
    # With several nodes sharing the database, this would fail runs still going on the
    # others; the row would need to say which node owns a run.
    _failed = Backups.fail_interrupted_runs()

    if enabled do
      jitter = :rand.uniform(:timer.seconds(8))
      Process.send_after(self(), :check_schedules, jitter)
    end

    {:ok,
     %{
       interval: interval,
       enabled: enabled,
       last_check_at: nil,
       jobs_dispatched: 0,
       runs: %{}
     }}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, Map.delete(state, :runs), state}
  end

  @impl true
  def handle_cast(:check_now, state) do
    send(self(), :check_schedules)
    {:noreply, state}
  end

  @impl true
  def handle_info(:check_schedules, state) do
    now = DateTime.utc_now()
    # Queues the scheduled runs whose slot has come, so this same check dispatches them.
    _taken = Backups.take_due_schedules(now)
    due_jobs = Backups.list_due_backups(now)

    runs =
      Enum.reduce(due_jobs, state.runs, fn job, runs ->
        task = dispatch(job, self())
        Map.put(runs, task.ref, %{job: job, pid: task.pid, started?: false})
      end)

    Process.send_after(self(), :check_schedules, state.interval)

    {:noreply,
     %{
       state
       | last_check_at: DateTime.utc_now(),
         jobs_dispatched: state.jobs_dispatched + length(due_jobs),
         runs: runs
     }}
  end

  # A run sends this the moment `start_backup/1` gives it the job, before it does
  # anything that can fail. A process's messages and its exit reach the scheduler in the
  # order it sent them, so this always arrives before the run's result or :DOWN.
  def handle_info({:run_started, pid}, state) do
    {ref, run} = Enum.find(state.runs, fn {_ref, run} -> run.pid == pid end)
    {:noreply, %{state | runs: Map.put(state.runs, ref, %{run | started?: true})}}
  end

  # A run that returned recorded its own outcome, or found the job already started by
  # another run.
  def handle_info({ref, _result}, state) when is_map_key(state.runs, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | runs: Map.delete(state.runs, ref)}}
  end

  # A job is dispatched again by every check that reads it while it is still `:pending`,
  # including one that reads it before the run dispatched by the previous check has
  # started it. Only the run that started the job may fail it: the job is failed by id,
  # so a second run that exited before starting would fail the first while it writes.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.runs, ref) do
    {run, runs} = Map.pop(state.runs, ref)

    if run.started? do
      case Backups.fail_abandoned_run(run.job.id, reason) do
        {:ok, _job} ->
          Logger.error("Backup job #{run.job.id} stopped before it finished: #{inspect(reason)}")

        {:error, :not_running} ->
          :ok = Backups.report_run_crash(run.job, :started, reason)
      end
    else
      :ok = Backups.report_run_crash(run.job, :before_start, reason)
    end

    {:noreply, %{state | runs: runs}}
  end

  defp dispatch(job, scheduler) do
    Task.Supervisor.async_nolink(Homelab.Backups.RunSupervisor, fn ->
      with {:ok, running_job} <- Backups.start_backup(job) do
        send(scheduler, {:run_started, self()})
        Backups.run_backup(running_job)
      end
    end)
  end
end
