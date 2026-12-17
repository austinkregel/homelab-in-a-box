defmodule Homelab.HeldRequests do
  @moduledoc """
  A Bypass server whose requests can be held open until the test lets them go, so a
  client can be caught in the middle of a request.

  Every held request has to have ended before Bypass's own check at the end of the test
  (the `on_exit` that `Bypass.open/1` registers). That check waits for any handler still
  running, and when the handler then ends, Bypass 2.1.0's `dispatch_awaiting_callers/1`
  calls `GenServer.stop(:normal)`, which stops a process registered as `:normal` rather
  than the instance, so the instance crashes. A few of those within seconds exceed
  `Bypass.Supervisor`'s restart limit and Bypass stops for every later test. A request
  held when a test ends gets there: the client dies with the test, and the server shuts
  the handler down while the check is waiting.

  `open/0` registers two callbacks around Bypass's check (ExUnit runs `on_exit`
  callbacks last registered first): one before it that releases every held request
  and waits for its handler to end, and one after it that fails the test if the
  instance did not end normally.

      held = HeldRequests.open()
      HeldRequests.hold(held, "POST", "/b/:key", &Plug.Conn.resp(&1, 200, ""))
      # ... start the client ...
      assert_receive {:request_held, handler}
      # ... the client is mid-request ...
      HeldRequests.release(handler)

  The process behind `held.tracker` records the held handlers and watches the instance.
  It is not linked to the test, so it outlives it until the last callback stops it.
  """

  use GenServer

  import ExUnit.Callbacks, only: [on_exit: 1]

  @enforce_keys [:bypass, :tracker]
  defstruct [:bypass, :tracker]

  @type t :: %__MODULE__{bypass: Bypass.t(), tracker: pid}

  @release_timeout 5_000

  @doc """
  Opens a Bypass server and registers the callbacks that release its held requests
  before Bypass's check and verify the instance afterwards.
  """
  @spec open() :: t
  def open do
    {:ok, tracker} = GenServer.start(__MODULE__, :ok)

    on_exit(fn ->
      reason = GenServer.call(tracker, :instance_ended, @release_timeout)
      :ok = GenServer.stop(tracker)

      unless reason == :normal do
        raise "the Bypass instance crashed when the test ended: #{inspect(reason)}"
      end
    end)

    bypass = Bypass.open()
    :ok = GenServer.call(tracker, {:watch, bypass.pid})

    on_exit(fn ->
      tracker
      |> GenServer.call(:close)
      |> Enum.each(&release/1)
    end)

    %__MODULE__{bypass: bypass, tracker: tracker}
  end

  @doc """
  Holds every request to `method` and `path` until `release/1`, then answers it with
  `respond`. The test that called this receives `{:request_held, handler}` as each one
  arrives. A request that arrives after the test ended is answered at once.
  """
  @spec hold(t, String.t() | :any, String.t() | :any, (Plug.Conn.t() -> Plug.Conn.t())) :: :ok
  def hold(%__MODULE__{bypass: bypass, tracker: tracker}, method, path, respond) do
    test = self()

    Bypass.stub(bypass, method, path, fn conn ->
      case GenServer.call(tracker, {:hold, self()}) do
        :held ->
          send(test, {:request_held, self()})

          receive do
            :release_held_request -> :ok
          end

        :closed ->
          :ok
      end

      respond.(conn)
    end)
  end

  @doc """
  Lets a held request go and waits for its handler to end. A handler that already ended,
  answered or shut down by the server, is left as it is.
  """
  @spec release(pid) :: :ok
  def release(handler) do
    ref = Process.monitor(handler)
    send(handler, :release_held_request)

    receive do
      {:DOWN, ^ref, :process, ^handler, _reason} -> :ok
    after
      @release_timeout ->
        raise "the held request's handler #{inspect(handler)} did not end within " <>
                "#{@release_timeout} ms of its release"
    end
  end

  @impl true
  def init(:ok) do
    {:ok, %{held: [], instance: nil, ended: nil, awaiting_end: nil}}
  end

  @impl true
  def handle_call({:watch, instance}, _from, state) do
    Process.monitor(instance)
    {:reply, :ok, %{state | instance: instance}}
  end

  def handle_call({:hold, _handler}, _from, %{held: :closed} = state) do
    {:reply, :closed, state}
  end

  def handle_call({:hold, handler}, _from, state) do
    {:reply, :held, %{state | held: [handler | state.held]}}
  end

  def handle_call(:close, _from, %{held: :closed} = state) do
    {:reply, [], state}
  end

  def handle_call(:close, _from, state) do
    {:reply, state.held, %{state | held: :closed}}
  end

  # The test ended before the instance was opened.
  def handle_call(:instance_ended, _from, %{instance: nil} = state) do
    {:reply, :normal, state}
  end

  def handle_call(:instance_ended, from, %{ended: nil} = state) do
    {:noreply, %{state | awaiting_end: from}}
  end

  def handle_call(:instance_ended, _from, state) do
    {:reply, state.ended, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, instance, reason}, %{instance: instance} = state) do
    if state.awaiting_end, do: GenServer.reply(state.awaiting_end, reason)
    {:noreply, %{state | ended: reason, awaiting_end: nil}}
  end
end
