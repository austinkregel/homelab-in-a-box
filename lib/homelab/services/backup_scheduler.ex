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

  Soon after it starts, and every hour, it has `Homelab.Backups.Inventory` compare what is
  recorded with what is at the destination. Before that it has HIAB ask for a confirmation of
  the recovery key that its own backups wait for (`Instance.ask_to_confirm_again/0`).

  Restores (`Homelab.Backups.request_restore/1`) are run and watched the same way, ahead
  of backups. So are backups of HIAB itself (`Homelab.Backups.Instance`): one that was asked
  for goes between the two, and a scheduled one after the apps' that are due, because it is
  HIAB's record of them.

  A run stops the app it is for. When the run dies, or cannot start the app again, the
  scheduler gives the app back (`Homelab.Backups.recover_holds/1`), and keeps trying until
  it can.
  """

  use GenServer
  require Logger

  alias Homelab.Backups
  alias Homelab.Backups.Instance
  alias Homelab.Backups.Inventory

  @default_interval :timer.minutes(5)

  # How often the destination is looked at while no page asks for it.
  @look_seconds 60 * 60

  # How soon to look again at a run that found its app busy, or an app that could not be
  # given back.
  @retry_interval :timer.seconds(30)

  # A run holds a frame of the archive three times over (the bytes, their sealed copy, and
  # the copy being sent), about 200 MB at the default frame size, and HIAB runs under a
  # 1 GB limit. Apps scheduled for the same minute wait their turn.
  @max_runs 2

  # How long a scheduled backup of HIAB itself lets the apps' go first.
  @apps_first_seconds 6 * 60 * 60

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
    _failed = Instance.fail_interrupted_runs()

    if enabled do
      jitter = :rand.uniform(:timer.seconds(8))
      Process.send_after(self(), :tick, jitter)
    end

    {:ok,
     %{
       interval: interval,
       enabled: enabled,
       last_check_at: nil,
       jobs_dispatched: 0,
       runs: %{},
       recovery: nil,
       look: nil,
       looked_at: nil
     }, {:continue, :recover}}
  end

  @impl true
  def handle_continue(:recover, state), do: {:noreply, recover(state)}

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, Map.drop(state, [:runs, :recovery, :look, :looked_at]), state}
  end

  @impl true
  def handle_cast(:check_now, state) do
    send(self(), :check_schedules)
    {:noreply, state}
  end

  # The one timer that re-arms itself. `:check_schedules` is also sent by everything that
  # wants a check sooner, so it must not start another.
  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.interval)
    handle_info(:check_schedules, look(state))
  end

  def handle_info(:check_schedules, state) do
    now = DateTime.utc_now()
    # Queues the scheduled runs whose slot has come, so this same check dispatches them.
    _taken = Backups.take_due_schedules(now)
    _taken = Instance.take_due_slot(now)
    state = recover(state)

    apps = Backups.list_due_backups(now)
    own = Enum.reject(Instance.list_pending(), &after_apps?(&1, apps, state, now))

    due =
      Enum.map(Backups.list_pending_restores(), &{:restore, &1}) ++
        Enum.map(own, &{:instance, &1}) ++ Enum.map(apps, &{:backup, &1})

    watched = MapSet.new(state.runs, fn {_ref, run} -> {run.kind, run.job.id} end)

    runs =
      due
      |> Enum.reject(fn {kind, job} -> MapSet.member?(watched, {kind, job.id}) end)
      |> Enum.take(@max_runs - map_size(state.runs))
      |> Map.new(fn {kind, job} ->
        task = dispatch(kind, job, self())
        {task.ref, %{kind: kind, job: job, pid: task.pid, started?: false}}
      end)

    {:noreply,
     %{
       state
       | last_check_at: DateTime.utc_now(),
         jobs_dispatched: state.jobs_dispatched + map_size(runs),
         runs: Map.merge(state.runs, runs)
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
  # another run. Either way its place is free, and a run may be waiting for it.
  def handle_info({ref, result}, state) when is_map_key(state.runs, ref) do
    Process.demonitor(ref, [:flush])

    case result do
      {:waiting, _job} -> Process.send_after(self(), :check_schedules, @retry_interval)
      _ended -> send(self(), :check_schedules)
    end

    {:noreply, %{state | runs: Map.delete(state.runs, ref)}}
  end

  def handle_info({ref, still_held}, %{recovery: ref} = state) do
    Process.demonitor(ref, [:flush])

    if still_held == [],
      do: send(self(), :check_schedules),
      else: Process.send_after(self(), :check_schedules, @retry_interval)

    {:noreply, %{state | recovery: nil}}
  end

  def handle_info({ref, _found}, %{look: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | look: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{look: ref} = state) do
    Logger.error("Looking at the backup destination crashed: #{inspect(reason)}")
    {:noreply, %{state | look: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{recovery: ref} = state) do
    Logger.error("Giving back an app stopped for a backup crashed: #{inspect(reason)}")
    Process.send_after(self(), :check_schedules, @retry_interval)
    {:noreply, %{state | recovery: nil}}
  end

  # Only the run that started the job may fail it: the job is failed by id, so a run that
  # exited before starting would fail whichever run did.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.runs, ref) do
    {run, runs} = Map.pop(state.runs, ref)
    report_dead(run, reason)

    # A run that did not start its job left it due, and whatever stopped it is likely
    # still there.
    if run.started?,
      do: send(self(), :check_schedules),
      else: Process.send_after(self(), :check_schedules, @retry_interval)

    {:noreply, %{state | runs: runs}}
  end

  defp report_dead(%{kind: :restore, started?: true, job: restore}, reason) do
    case Backups.fail_abandoned_restore(restore.id, reason) do
      {:ok, _restore} ->
        Logger.error("Restore #{restore.id} stopped before it finished: #{inspect(reason)}")

      {:error, :not_running} ->
        Logger.error("Restore #{restore.id} ended, but announcing it failed: #{inspect(reason)}")
    end
  end

  defp report_dead(%{kind: :restore, job: restore}, reason) do
    Logger.error("Restore #{restore.id} stopped before it started: #{inspect(reason)}")
  end

  defp report_dead(%{kind: :instance, started?: true, job: backup}, reason) do
    case Instance.fail_abandoned_run(backup.id, reason) do
      {:ok, _backup} ->
        Logger.error("The backup of HIAB stopped before it finished: #{inspect(reason)}")

      {:error, :not_running} ->
        :ok = Instance.report_run_crash(backup, :after_outcome, reason)
    end
  end

  defp report_dead(%{kind: :instance, job: backup}, reason),
    do: :ok = Instance.report_run_crash(backup, :before_start, reason)

  defp report_dead(%{started?: true, job: job}, reason) do
    case Backups.fail_abandoned_run(job.id, reason) do
      {:ok, _job} ->
        Logger.error("Backup job #{job.id} stopped before it finished: #{inspect(reason)}")

      {:error, :not_running} ->
        :ok = Backups.report_run_crash(job, :started, reason)
    end
  end

  defp report_dead(%{job: job}, reason),
    do: :ok = Backups.report_run_crash(job, :before_start, reason)

  # Whether a backup of HIAB itself waits for those of apps that are due or running. One that
  # has waited long enough goes next, or a queue that never empties would keep it from ever
  # running.
  defp after_apps?(%{trigger: :manual}, _apps, _state, _now), do: false

  defp after_apps?(%{inserted_at: queued_at}, apps, state, now) do
    running? = Enum.any?(state.runs, fn {_ref, run} -> run.kind == :backup end)
    waited = NaiveDateTime.diff(DateTime.to_naive(now), queued_at)
    (apps != [] or running?) and waited < @apps_first_seconds
  end

  # The destination can take minutes to answer, so this is a task.
  defp look(%{look: nil, looked_at: at} = state) do
    now = DateTime.utc_now()

    if at && DateTime.diff(now, at) < @look_seconds do
      state
    else
      task =
        Task.Supervisor.async_nolink(Homelab.Backups.RunSupervisor, fn ->
          :ok = Instance.ask_to_confirm_again()
          Inventory.look()
        end)

      %{state | look: task.ref, looked_at: now}
    end
  end

  defp look(state), do: state

  # Which holds have no run is decided here, in the one process that starts runs: a hold
  # taken after this reads them belongs to a run that is alive. Giving an app back waits
  # on Docker, so that part is a task.
  defp recover(%{recovery: nil} = state) do
    # A backup of HIAB itself holds no app.
    running = for {_ref, run} <- state.runs, run.kind != :instance, do: deployment_id(run)

    case Backups.orphaned_holds(running) do
      [] ->
        state

      holds ->
        task =
          Task.Supervisor.async_nolink(Homelab.Backups.RunSupervisor, fn ->
            Backups.recover_holds(holds)
          end)

        %{state | recovery: task.ref}
    end
  end

  defp recover(state), do: state

  defp deployment_id(%{kind: :restore, job: restore}), do: restore.backup_job.deployment_id
  defp deployment_id(%{kind: :backup, job: job}), do: job.deployment_id

  defp dispatch(:backup, job, scheduler) do
    Task.Supervisor.async_nolink(Homelab.Backups.RunSupervisor, fn ->
      with {:ok, running_job} <- Backups.start_backup(job) do
        send(scheduler, {:run_started, self()})
        Backups.run_backup(running_job)
      end
    end)
  end

  defp dispatch(:instance, backup, scheduler) do
    Task.Supervisor.async_nolink(Homelab.Backups.RunSupervisor, fn ->
      with {:ok, running} <- Instance.start_run(backup) do
        send(scheduler, {:run_started, self()})
        Instance.run(running)
      end
    end)
  end

  defp dispatch(:restore, restore, scheduler) do
    Task.Supervisor.async_nolink(Homelab.Backups.RunSupervisor, fn ->
      with {:ok, running} <- Backups.start_restore(restore) do
        send(scheduler, {:run_started, self()})
        Backups.run_restore(running)
      end
    end)
  end
end
