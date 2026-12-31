defmodule Homelab.Backups.Looks do
  @moduledoc """
  Runs the looks at the destination (`Homelab.Backups.Inventory`), one at a time.

  Two at once would each record what they find. Everybody who asks while one runs gets the
  next, which starts when it ends and sees what they asked about. So however many ask, one
  runs and one waits.

  ## Time limit

  A look is stopped after half an hour, and it is then not known whether any backup can be
  restored (`Inventory.unlisted/0`), as when the destination does not answer. A look at
  10,000 objects that all have to be asked for one by one, at a second each and eight at a
  time, takes 21 minutes.

  What it wrote until then stays, and the next one goes on from there.

  A folder on a disk that has stopped answering is worse than slow. A process that is in a
  call to it can be stopped, but not the thread the call is in, and the VM has ten of those
  for all of its files. So after a look at a folder was stopped, one process asks the
  folder for one file, and until that is answered no other look goes near the folder: each ends
  at once, with the same result.
  """

  use GenServer

  alias Homelab.Backups.Inventory
  alias Homelab.Backups.TargetConfig
  alias Homelab.Backups.Targets.LocalDisk

  require Logger

  @limit :timer.minutes(30)

  @doc "`:limit` is in milliseconds."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, Keyword.get(opts, :limit, @limit),
      name: Keyword.get(opts, :name, __MODULE__)
    )
  end

  @doc "Waits for a look that starts from now on, and returns what it found."
  @spec next(GenServer.server()) :: {:ok, [map()]} | {:error, term()}
  def next(looks \\ __MODULE__), do: GenServer.call(looks, :next, :infinity)

  # `asked` are who the running look is for, `waiting` who the next one is, and `silent` is
  # the folder that did not answer with the process that asks it.
  @impl true
  def init(limit) do
    Process.flag(:trap_exit, true)
    {:ok, %{limit: limit, look: nil, asked: [], waiting: [], silent: nil}}
  end

  @impl true
  def handle_call(:next, from, state),
    do: {:noreply, start(%{state | waiting: [from | state.waiting]})}

  @impl true
  def handle_info({ref, silent}, %{look: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, start(%{state | look: nil, silent: silent})}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{look: ref} = state) do
    answer(state.asked, {:error, reason})
    {:noreply, start(%{state | look: nil})}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  defp start(%{look: nil, waiting: [_ | _] = asked} = state) do
    %{limit: limit, silent: silent} = state

    look =
      Task.async(fn ->
        {result, silent} = look(limit, silent)
        answer(asked, result)
        silent
      end)

    %{state | look: look.ref, asked: asked, waiting: []}
  end

  defp start(state), do: state

  defp answer(asked, result), do: Enum.each(asked, &GenServer.reply(&1, result))

  # -- one look --

  defp look(limit, silent) do
    if silent?(silent) do
      {given_up(:destination_silent), silent}
    else
      Process.flag(:trap_exit, true)
      task = Task.async(&Inventory.compare/0)

      case Task.yield(task, limit) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> {result, nil}
        {:exit, reason} -> {given_up(reason), nil}
        nil -> {given_up(:destination_too_slow), ask_folder()}
      end
    end
  end

  defp given_up(reason) do
    Logger.error("Looking at the backup destination was given up: #{inspect(reason)}")
    :ok = Inventory.unlisted()
    {:error, reason}
  end

  defp silent?(nil), do: false

  defp silent?({root, asking}),
    do:
      Process.alive?(asking) and match?({:ok, LocalDisk, %{root: ^root}}, TargetConfig.resolve())

  defp ask_folder do
    case TargetConfig.resolve() do
      {:ok, LocalDisk, %{root: root} = config} ->
        {root, spawn(fn -> LocalDisk.marked?(config) end)}

      _not_a_folder ->
        nil
    end
  end
end
