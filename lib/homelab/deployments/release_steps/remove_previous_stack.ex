defmodule Homelab.Deployments.ReleaseSteps.RemovePreviousStack do
  @moduledoc """
  Removes the containers `SetAsideStack` set aside, once the donor and every child of
  the new stack is proven. Planned after the last child's container and health steps.

  This is where a network-namespace stack's replacement becomes final. Before it, a
  failure brings the previous stack back; after it, the previous containers are gone and
  a later failure keeps the new stack, the same as `DeployContainer` keeps a container
  whose predecessor no longer exists.

  No compensation: a removed container cannot be given back.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Deployments.ReleaseSteps.SetAsideStack

  @impl true
  def run(_step, ctx) do
    with {:ok, records} <- SetAsideStack.records(ctx.release),
         :ok <- remove_all(Enum.reverse(records)) do
      {:ok, %{"removed" => Enum.map(records, & &1["id"])}}
    end
  end

  # Every container is tried, so the failed step names each one left behind.
  defp remove_all(records) do
    records
    |> Enum.flat_map(fn record ->
      case orchestrator().remove_set_aside(record) do
        :ok -> []
        {:error, reason} -> [reason]
      end
    end)
    |> case do
      [] -> :ok
      failures -> {:error, {:previous_stack_not_removed, failures}}
    end
  end

  defp orchestrator, do: Homelab.Config.orchestrator()
end
