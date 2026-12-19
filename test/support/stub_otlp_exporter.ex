defmodule Homelab.Test.StubOtlpExporter do
  @moduledoc """
  Stands in for one of the SDK's OTLP exporters behind `Homelab.Observability.Exporter`.

  Each `export/3` takes the next outcome from the agent given as `:outcomes` at init: a
  value it returns (`:ok`, `:error`, `:failed_retryable`, …) or `{:raise, message}`, which
  it raises. Every batch it is handed is sent to the `:test_pid`. Given `:init_raises`
  instead, `init/1` raises that message.
  """

  def init(%{init_raises: message}), do: raise(message)

  def init(%{outcomes: agent, test_pid: test_pid}),
    do: {:ok, %{outcomes: agent, test_pid: test_pid}}

  def export(batch, _resource, %{outcomes: agent, test_pid: test_pid}) do
    send(test_pid, {:exported, batch})

    case Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end) do
      {:raise, message} -> raise message
      outcome -> outcome
    end
  end

  def shutdown(_state), do: :ok
end
