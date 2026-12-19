defmodule Homelab.Test.OtelPeer do
  @moduledoc """
  A separate BEAM node for a test that starts the OpenTelemetry SDK.

  Starting the SDK sets process-global state (the default tracer and meter in
  `:persistent_term`, a `:logger` handler, `:telemetry` handlers) that stopping its
  applications does not undo, so a test that starts it in the test node would leave it
  exporting for every test after. The peer runs on the test node's code path and is
  stopped when the test ends, taking that state with it.

  `env` is added to the peer's OS environment, which the SDK reads directly
  (`OTEL_SERVICE_NAME`, for one).

  The peer's stdout log handler is off, because its output would land in the middle of
  the test run's. Handlers added in the peer, the OTLP one included, still get every
  event.
  """

  import ExUnit.Callbacks

  @call_timeout 30_000

  @doc "Starts a peer with Elixir and Logger running, stopped when the test ends."
  def start!(env \\ %{}) do
    args = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    peer =
      start_supervised!(%{
        id: {__MODULE__, make_ref()},
        start:
          {:peer, :start_link,
           [
             %{connection: 0, args: args}
           ]}
      })

    # Set in the peer rather than given to `:peer.start_link/1`, which drops a variable
    # whose value is empty.
    for {name, value} <- env, do: :ok = call(peer, System, :put_env, [name, value])

    for app <- [:elixir, :logger, :telemetry] do
      {:ok, _} = call(peer, Application, :ensure_all_started, [app])
    end

    :ok = call(peer, :logger, :update_handler_config, [:default, :level, :none])

    peer
  end

  @doc "Calls `module.function(args)` in the peer."
  def call(peer, module, function, args),
    do: :peer.call(peer, module, function, args, @call_timeout)
end
