defmodule Homelab.Deployments.ReleaseSteps.RemovePreviousStack do
  @moduledoc """
  Removes the containers `SetAsideStack` set aside, once the donor and every child of
  the new stack is proven. Planned after the last child's container and health steps.

  This is where a network-namespace stack's replacement becomes final. Before it, a
  failure brings the previous stack back; after it, the previous containers are gone and
  a later failure keeps the new stack, the same as `DeployContainer` keeps a container
  whose predecessor no longer exists.

  No compensation: a removed container cannot be given back.

  ## Containers it could not remove

  The step is advisory, so a container it could not remove fails the step, names the
  container, and the release keeps the new stack. The container stays stopped, with
  restart policy `no`, under `<name>-previous`. That name is also what a replace cut
  short leaves (see `DockerEngine.deploy/1`), and a deploy that took it for one would
  put this container back in place of the proven one. So before anything deploys a
  member again, `remove_left_behind/1` finishes the removal from what the release
  recorded: the failed step and its release's set-aside records.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  import Ecto.Query

  alias Homelab.Deployments.{Deployment, Releases, ReleaseStep}
  alias Homelab.Deployments.ReleaseSteps.SetAsideStack
  alias Homelab.Repo

  @impl true
  def run(_step, ctx) do
    with {:ok, records} <- SetAsideStack.records(ctx.release),
         :ok <- remove_all(Enum.reverse(records)) do
      {:ok, %{"removed" => Enum.map(records, & &1["id"])}}
    end
  end

  @doc """
  Removes every container an earlier, finished stack swap set aside and could not
  remove, for each release whose set-aside records name one of `deployment_ids`.

  A swap is finished once its `:remove_previous_stack` step has run, so a step that
  failed marks containers that must never run again. Each is removed by the id the
  release recorded, and the failed step then records what was removed, so it is not
  tried again. A recorded container that a deployment row names now is that
  deployment's container, not a leftover, and is not touched.

  Returns `:ok`, or `{:error, {:previous_stack_left_behind, release_id, failures}}` for
  the first release whose containers still cannot be removed.
  """
  def remove_left_behind(deployment_ids) do
    wanted = MapSet.new(deployment_ids)

    unfinished_removals()
    |> Enum.filter(fn {_step, records} ->
      Enum.any?(records, &MapSet.member?(wanted, &1["deployment_id"]))
    end)
    |> Enum.reduce_while(:ok, fn {step, records}, :ok ->
      case remove_all(Enum.reverse(records)) do
        # Not under a lease: the step is another release's failed step, which its own
        # runner never writes again; this is also called outside any release (the
        # deployment's standalone deploy); and it records containers this call has just
        # removed, which stays true whoever writes it.
        :ok ->
          _ = Releases.record_step_handle(step, %{"removed" => Enum.map(records, & &1["id"])})
          {:cont, :ok}

        {:error, {:previous_stack_not_removed, failures}} ->
          {:halt, {:error, {:previous_stack_left_behind, step.release_id, failures}}}
      end
    end)
  end

  # Failed removal steps that have not been finished since, each with the containers
  # its release set aside that no deployment row names.
  defp unfinished_removals do
    ReleaseStep
    |> where([s], s.type == :remove_previous_stack and s.status == :failed)
    |> order_by([s], asc: s.id)
    |> Repo.all()
    |> Enum.reject(&Map.has_key?(&1.resource_handle || %{}, "removed"))
    |> Enum.flat_map(fn step ->
      case SetAsideStack.records(%{id: step.release_id}) do
        {:ok, records} -> [{step, Enum.reject(records, &named_by_row?/1)}]
        {:error, _never_set_aside} -> []
      end
    end)
  end

  defp named_by_row?(%{"id" => id}),
    do: Repo.exists?(from d in Deployment, where: d.external_id == ^id)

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
