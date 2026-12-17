defmodule Homelab.Services.BackupSupervisor do
  @moduledoc """
  The backup runs and the scheduler that watches them, which live and die together.

  `Homelab.Services.BackupScheduler` starts every run as a task under
  `Homelab.Backups.RunSupervisor` and is the only process that knows which job each
  task is running. `:one_for_all` keeps that true: when either one goes down, both are
  restarted, so no run outlives the scheduler that was watching it, and the new
  scheduler can fail every job left `:running` before it starts any.

  `opts` are passed to the scheduler.
  """

  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    children = [
      {Task.Supervisor, name: Homelab.Backups.RunSupervisor},
      {Homelab.Services.BackupScheduler, opts}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
