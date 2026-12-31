defmodule Homelab.CrashReportsTest do
  @moduledoc """
  A process that crashes while it holds the environment of a deployment reports the names
  of the variables and none of their values.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Homelab.CrashReports
  alias Homelab.Observability.LogMetadata

  doctest CrashReports

  @secret "hunter2-in-the-clear"
  @env %{"DB_PASSWORD" => @secret}

  # A server that fails in the way its message says, holding `@env` as its state.
  defmodule Holder do
    use GenServer

    def start_link(env), do: GenServer.start_link(__MODULE__, env)

    @impl true
    def init(env), do: {:ok, %{env: env}}

    @impl true
    def handle_info({:key_error, _env}, state), do: {:noreply, Map.fetch!(state, :missing)}

    def handle_info({:no_match, _env}, state) do
      :nothing = Function.identity(state.env)
      {:noreply, state}
    end

    def handle_info({:no_clause, env}, state), do: {:noreply, only_atoms(env, state)}
    def handle_info({:exit, env}, _state), do: exit({:gave_up, {__MODULE__, :read, [env]}})
    def handle_info({:throw, env}, _state), do: throw({:bad, env, :stop})

    defp only_atoms(env, state) when is_atom(env), do: state
  end

  # A web app whose every request fails, holding what it was sent.
  defmodule FailingPlug do
    @behaviour Plug

    @impl true
    def init(env), do: env

    @impl true
    def call(conn, env) do
      conn = %{conn | params: %{"env" => env}}
      Map.fetch!(conn.params, "missing")
    end
  end

  setup do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  # The metadata of what is logged, as the log export reads it.
  defp export_metadata do
    test = self()
    id = :crash_reports_test

    :ok = :logger.add_handler(id, __MODULE__, %{config: %{test: test}, level: :error})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  @doc false
  def log(event, %{config: %{test: test}}) do
    %{meta: meta} = LogMetadata.filter(event, [])
    send(test, {:exported, meta})
  end

  defp crash(how) do
    pid = start_supervised!({Holder, @env}, restart: :temporary, id: how)
    ref = Process.monitor(pid)
    send(pid, {how, @env})
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  for {how, says} <- [
        key_error: "key :missing not found in",
        no_match: "no match of right hand side value",
        no_clause: "no function clause matching",
        exit: ":gave_up",
        throw: ":bad"
      ] do
    test "a server that crashed (#{how}) is reported without the values it held" do
      export_metadata()
      log = capture_log(fn -> crash(unquote(how)) end)

      assert log =~ "GenServer"
      assert log =~ "State: %{env: %{\"DB_PASSWORD\" => \"[hidden]\"}}"
      assert log =~ unquote(says)
      refute log =~ @secret

      assert_received {:exported, %{crash_reason: reason} = meta}
      assert reason =~ unquote(says)
      refute inspect(meta) =~ @secret
    end
  end

  test "neither is a task, nor a plain process" do
    export_metadata()
    supervisor = start_supervised!(Task.Supervisor)
    fail = fn env -> Map.fetch!(env, :missing) end

    log =
      capture_log(fn ->
        for start <- [
              fn -> Task.Supervisor.start_child(supervisor, fn -> fail.(@env) end) end,
              fn -> Task.Supervisor.start_child(supervisor, Map, :fetch!, [@env, :missing]) end,
              fn -> {:ok, spawn(fn -> fail.(@env) end)} end,
              fn -> {:ok, spawn(Map, :fetch!, [@env, :missing])} end
            ] do
          {:ok, pid} = start.()
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
          assert_receive {:exported, meta}
          refute inspect(meta) =~ @secret
        end
      end)

    assert log =~ "Task"
    assert log =~ "raised an exception"
    assert log =~ "DB_PASSWORD"
    refute log =~ @secret
  end

  test "a failed request is logged without what it was sent" do
    export_metadata()
    bandit = [plug: {FailingPlug, @env}, port: 0, ip: :loopback, startup_log: false]
    server = start_supervised!({Bandit, bandit})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    log =
      capture_log(fn ->
        assert %{status: 500} = Req.get!("http://127.0.0.1:#{port}/", retry: false)
      end)

    assert log =~
             ~s(key "missing" not found in:\n\n    %{"env" => %{"DB_PASSWORD" => "[hidden]"}})

    refute log =~ @secret

    assert_received {:exported, %{conn: conn} = meta}
    assert conn =~ "Plug.Conn"
    refute inspect(meta) =~ @secret
  end

  test "what is not a crash is logged as it is written" do
    assert capture_log(fn -> Logger.bare_log(:error, "pulled notes:1.2") end) =~ "notes:1.2"
    assert capture_log(fn -> Logger.bare_log(:error, image: "notes:1.2") end) =~ "notes:1.2"
  end

  test "a telemetry handler that is covered is given the exception without its terms" do
    id = {__MODULE__, :handler}
    events = [[:crash_reports, :start], [:crash_reports, :exception]]
    :ok = :telemetry.attach_many(id, events, &__MODULE__.report/4, %{test: self()})
    on_exit(fn -> :telemetry.detach(id) end)

    :ok = CrashReports.cover_telemetry(id, [:crash_reports, :exception])

    :telemetry.execute([:crash_reports, :start], %{n: 1}, %{name: "deploy"})
    assert_received {[:crash_reports, :start], %{n: 1}, %{name: "deploy"}}

    :telemetry.execute([:crash_reports, :exception], %{}, %{
      kind: :error,
      reason: %KeyError{key: :missing, term: @env},
      stacktrace: [{Map, :fetch!, [@env, :missing], []}]
    })

    assert_received {[:crash_reports, :exception], %{}, metadata}
    assert metadata.kind == :error
    assert Exception.message(metadata.reason) =~ "DB_PASSWORD"
    assert [{Map, :fetch!, [%{"DB_PASSWORD" => "[hidden]"}, :missing], []}] = metadata.stacktrace
    refute inspect(metadata) =~ @secret
  end

  @doc false
  def report(event, measurements, metadata, %{test: test}),
    do: send(test, {event, measurements, metadata})

  test "a changeset that could not be saved names the field, not what was typed" do
    message =
      %Homelab.Settings.SystemSetting{}
      |> Ecto.Changeset.cast(%{"value" => @secret}, [:value])
      |> Ecto.Changeset.validate_required([:key])
      |> then(&%Ecto.InvalidChangesetError{action: :insert, changeset: &1})
      |> CrashReports.scrub()
      |> Exception.message()

    assert message =~ "can't be blank"
    refute message =~ @secret
  end
end
