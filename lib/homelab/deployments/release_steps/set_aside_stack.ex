defmodule Homelab.Deployments.ReleaseSteps.SetAsideStack do
  @moduledoc """
  Sets a whole network-namespace stack aside before any of it is replaced, so that a
  release that fails anywhere gives the previous stack back working.

  Replacing one container at a time does not work for a stack. Stopping the donor ends
  the namespace every child joined: the children keep running with only a loopback
  interface. Starting the donor again creates a new namespace, which a child joins only
  by being started again; re-creating the donor mints a new container id that the old
  children can never join. So once the donor's replacement starts, an old child is
  either cut off or gone, and a failure further on left the stack half old and half
  new with some children unreachable.

  This step runs after every member's image is pulled and before the donor's container
  step:

    1. It builds every member's spec, so a child that cannot be deployed (a required
       env var missing, say) fails the release before anything is stopped. Then it
       removes what an earlier finished swap of these members could not
       (`RemovePreviousStack.remove_left_behind/1`): those containers hold the
       `-previous` names this step renames to. One that still cannot be removed fails
       the release, again before anything is stopped.
    2. It records, for every member, what its row says and, for every member that has a
       container, the container's name, restart policy and whether it was running.
       This is persisted on the step before anything is touched.
    3. It sets every container aside (`orchestrator.set_aside/1`): children first, the
       donor last. Nothing of the old stack runs while the new one is brought up, so two
       donors never run at once and no old and new container share data.

  The container steps then create each new member on its free name and prove it, and
  `RemovePreviousStack` removes the set-aside containers once every member is proven.

  Compensation, when the release fails before that, brings the previous stack back in
  order: the donor first, then each child, so every child joins the namespace the donor
  is running with. Each member's new container is removed just before its previous one
  is started, so two of a member never run together, and each row gets back what it
  said before. `DeployContainer` leaves these members to this step. A child that had no
  set-aside container but was given a new one in the new donor's namespace has that
  container removed too: it cannot run once the donor goes back. After
  `RemovePreviousStack` has run there is nothing to bring back, and the new stack stays.

  A release superseded while its stack is set aside gives it back before handing over
  (`ReleaseRunner`), since no successor can finish a swap it did not start.

  ## One app on its own

  The move onto a route network (`Homelab.Deployments.RouteMove`) uses the same steps for
  an app that shares its namespace with nothing: a stack of one. Its previous container has
  to outlast the check that the new one's route answers, which a plain replace does not
  allow, because it removes the previous container once the new one is healthy. Such a
  release is planned with `"refuse_stopped" => true`: an app the operator stopped since is
  left stopped, and the release fails before anything is touched.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Releases, SpecBuilder}
  alias Homelab.Deployments.ReleaseSteps.{DeployContainer, RemovePreviousStack}
  alias Homelab.Services.Reconciler

  # `RemovePreviousStack` has run, so the new stack is final. Its step has no
  # compensation, so a rollback walking past it marks it `:compensated`, and it is
  # advisory, so one that could not remove every previous container is `:failed` while
  # the release goes on with the new stack. One whose compensation was stopped is
  # `:compensation_failed`, and had run all the same.
  @final [:completed, :compensated, :compensation_failed, :failed]

  @impl true
  def run(step, ctx) do
    members = Enum.map(step.resource_handle["deployment_ids"], &Deployments.get_deployment!/1)
    donor = hd(members)

    with :ok <- check_not_stopped(step.resource_handle, members),
         :ok <- check_specs(members, donor),
         :ok <- RemovePreviousStack.remove_left_behind(Enum.map(members, & &1.id)),
         {:ok, handle} <- record(step, members, ctx),
         :ok <- set_aside_all(handle) do
      {:ok, handle}
    end
  end

  defp check_not_stopped(%{"refuse_stopped" => true}, members) do
    case Enum.find(members, &Deployment.operator_stopped?/1) do
      nil -> :ok
      stopped -> {:error, {:stopped_by_operator, stopped.id}}
    end
  end

  defp check_not_stopped(_handle, _members), do: :ok

  # Every member must be deployable before the stack is stopped. A child's spec names
  # its donor's container, so a donor with no container yet fails a child's build with
  # `:netns_donor_not_running`; this release is about to create that container, so the
  # rest of the child's spec is what is being checked. `SpecBuilder.build/1` checks the
  # required env before it resolves the donor.
  defp check_specs(members, donor) do
    Enum.reduce_while(members, :ok, fn member, :ok ->
      case SpecBuilder.build(Deployments.with_associations(member)) do
        {:ok, _spec} ->
          {:cont, :ok}

        {:error, {:netns_donor_not_running, donor_id}} when donor_id == donor.id ->
          {:cont, :ok}

        {:error, reason} ->
          DeployContainer.mark_failed(member, reason)
          {:halt, {:error, {:spec_build_failed, member.id, reason}}}
      end
    end)
  end

  # A re-run after a crash keeps what the first attempt recorded: by then the containers
  # may already be stopped, renamed and stripped of their restart policy.
  defp record(%{resource_handle: %{"rows" => _, "set_aside" => _} = handle}, _members, _ctx),
    do: {:ok, Map.take(handle, ["deployment_ids", "rows", "set_aside"])}

  defp record(step, members, ctx) do
    with {:ok, records} <- read_records(members) do
      handle = %{
        "deployment_ids" => Enum.map(members, & &1.id),
        "rows" => Enum.map(members, &row/1),
        "set_aside" => records
      }

      _ = Releases.record_step_handle(step, handle, lease: ctx[:lease_owner])
      {:ok, handle}
    end
  end

  defp row(member) do
    %{
      "deployment_id" => member.id,
      "external_id" => member.external_id,
      "status" => to_string(member.status),
      "error_message" => member.error_message,
      "netns_parent_external_id" => member.netns_parent_external_id
    }
  end

  # A member whose row names no container, or a container the daemon no longer has, has
  # nothing to set aside: its container step creates one from nothing.
  defp read_records(members) do
    Enum.reduce_while(members, {:ok, []}, fn
      %{external_id: nil}, acc ->
        {:cont, acc}

      member, {:ok, acc} ->
        case orchestrator().set_aside_record(member.external_id) do
          {:ok, record} ->
            {:cont, {:ok, acc ++ [Map.put(record, "deployment_id", member.id)]}}

          {:error, :not_found} ->
            {:cont, {:ok, acc}}

          {:error, reason} ->
            {:halt, {:error, {:set_aside_unreadable, member.id, member.external_id, reason}}}
        end
    end)
  end

  # Children first, the donor last. On a failure part way, whatever was set aside is
  # brought back before the step fails: a failed step is not compensated.
  defp set_aside_all(%{"set_aside" => records} = handle) do
    records
    |> Enum.reverse()
    |> Enum.reduce_while(:ok, fn record, :ok ->
      case orchestrator().set_aside(record) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      :ok ->
        :ok

      {:error, reason} ->
        case give_back(handle) do
          :ok -> {:error, reason}
          {:error, restore_reason} -> {:error, {:stack_not_restored, restore_reason, reason}}
        end
    end
  end

  @impl true
  def compensate(step, ctx) do
    if final?(ctx.release) do
      :ok
    else
      give_back(step.resource_handle)
    end
  end

  # The donor first: a child can only be started once the container whose namespace it
  # names is running. If the donor cannot be brought back, no child can be, so the
  # failure stops there. Each child is tried, and every one that could not be brought
  # back is reported.
  #
  # Any of them can lack a check that its app is to have by now, and its replacement had.
  # A container that was stopped when it was set aside is not started.
  defp give_back(%{"set_aside" => records} = handle) do
    case Enum.reject(records, &(&1["running"] == false)) do
      [] ->
        reinstate_stack(handle)

      starting ->
        Reconciler.close_before_start(Enum.map(starting, & &1["id"]))
        given_back = reinstate_stack(handle)
        # The record of a Swarm service does not say whether it ran, and Swarm can still be
        # putting its previous spec back. The reconciler waits for the release to end.
        Reconciler.done_starting(for %{"running" => true, "id" => id} <- starting, do: id)
        given_back
    end
  end

  defp give_back(_handle), do: :ok

  defp reinstate_stack(handle) do
    %{"set_aside" => records, "rows" => rows, "deployment_ids" => [donor_id | _]} = handle
    {donor_records, child_records} = Enum.split_with(records, &(&1["deployment_id"] == donor_id))

    with :ok <- reinstate_all(donor_records, rows) do
      failures =
        Enum.flat_map(child_records, &reinstate_failures(&1, rows)) ++
          if(donor_records == [], do: [], else: remove_new_children(records, rows, donor_id))

      case failures do
        [] -> :ok
        _ -> {:error, {:stack_not_restored, failures}}
      end
    end
  end

  defp reinstate_failures(record, rows) do
    case reinstate(record, rows) do
      :ok -> []
      {:error, reason} -> [reason]
    end
  end

  defp reinstate_all(records, rows) do
    Enum.reduce_while(records, :ok, fn record, :ok ->
      case reinstate(record, rows) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:stack_not_restored, [reason]}}}
      end
    end)
  end

  # A container that could not be brought back still exists, set aside or part way back,
  # and its replacement may already be gone. The row names it and says why.
  defp reinstate(%{"deployment_id" => id} = record, rows) do
    case orchestrator().reinstate(Map.put(record, "created", created(record))) do
      :ok ->
        restore_row(id, rows)

      {:error, reason} ->
        row = Enum.find(rows, &(&1["deployment_id"] == id))

        failed_row =
          Map.merge(row, %{
            "external_id" => record["id"],
            "status" => "failed",
            "error_message" =>
              "The previous container could not be brought back: #{inspect(reason)}"
          })

        case restore_row(id, [failed_row]) do
          :ok -> {:error, reason}
          {:error, row_reason} -> {:error, {reason, row_reason}}
        end
    end
  end

  # What the release created in the member's place: what its row names by now, or what is
  # under the name it is deployed with, when HIAB stopped before the row was written.
  defp created(%{"deployment_id" => id, "id" => previous}) do
    case Deployments.get_deployment(id) do
      {:ok, member} ->
        member = Deployments.with_associations(member)
        name = SpecBuilder.service_name(member.tenant, member.app_template)
        Enum.reject([member.external_id, name], &(&1 in [nil, previous]))

      {:error, :not_found} ->
        []
    end
  end

  # A child that had no container to set aside but got one in this release lives in
  # the new donor's namespace, which is gone once the previous donor is back.
  defp remove_new_children(records, rows, donor_id) do
    set_aside_ids = MapSet.new(records, & &1["deployment_id"])

    rows
    |> Enum.reject(
      &(&1["deployment_id"] == donor_id or MapSet.member?(set_aside_ids, &1["deployment_id"]))
    )
    |> Enum.flat_map(&remove_if_new(&1, Deployments.get_deployment(&1["deployment_id"])))
  end

  defp remove_if_new(%{"external_id" => recorded} = row, {:ok, %{external_id: current}})
       when is_binary(current) and current != recorded,
       do: remove_new_child(current, row)

  defp remove_if_new(_row, _unchanged_or_none), do: []

  defp remove_new_child(container_id, row) do
    with :ok <- orchestrator().undeploy(container_id),
         :ok <- restore_row(row["deployment_id"], [row]) do
      []
    else
      {:error, reason} ->
        [{:new_container_not_removed, row["deployment_id"], container_id, reason}]
    end
  end

  defp restore_row(deployment_id, rows) do
    row = Enum.find(rows, &(&1["deployment_id"] == deployment_id))

    case Deployments.get_deployment(deployment_id) do
      {:ok, deployment} ->
        case Deployments.update_deployment(deployment, %{
               external_id: row["external_id"],
               status: String.to_existing_atom(row["status"]),
               error_message: row["error_message"],
               netns_parent_external_id: row["netns_parent_external_id"]
             }) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:restore_row_failed, deployment_id, reason}}
        end

      {:error, :not_found} ->
        :ok
    end
  end

  @doc """
  True when `release` has set its stack aside and not yet removed it: the previous
  donor and children are stopped, and only this release's compensation brings them back.
  """
  def open?(release) do
    steps = Releases.get_release(release.id).steps

    status_of(steps, :set_aside_stack) == :completed and
      status_of(steps, :remove_previous_stack) not in @final
  end

  @doc """
  True when `release` may have stopped the containers it recorded, and neither removed them
  nor brought them back, whichever step it is in. A release a crash interrupted is one:
  until a runner picks it up again nothing else may act on its members, and it holds no
  lease that says so.
  """
  def swapping?(release) do
    steps = Releases.get_release(release.id).steps

    Enum.any?(steps, &(&1.type == :set_aside_stack and Map.has_key?(&1.resource_handle, "rows"))) and
      status_of(steps, :remove_previous_stack) not in @final
  end

  @doc """
  What `release` recorded of `deployment_id`'s previous container when it set that aside,
  so its container step deploys beside it rather than replacing it. Nil when it did not.
  """
  def record_of(nil, _deployment_id), do: nil

  def record_of(release, deployment_id) do
    release.id
    |> Releases.get_release()
    |> Map.fetch!(:steps)
    |> Enum.find(&(&1.type == :set_aside_stack and &1.status == :completed))
    |> case do
      %{resource_handle: %{"set_aside" => records}} ->
        Enum.find(records, &(&1["deployment_id"] == deployment_id))

      _ ->
        nil
    end
  end

  @doc "The containers `release` set aside, from its completed `:set_aside_stack` step."
  def records(release) do
    release.id
    |> Releases.get_release()
    |> Map.fetch!(:steps)
    |> Enum.find(&(&1.type == :set_aside_stack))
    |> case do
      %{status: :completed, resource_handle: %{"set_aside" => records}} -> {:ok, records}
      nil -> {:error, :no_set_aside_step}
      %{status: status} -> {:error, {:stack_not_set_aside, status}}
    end
  end

  defp final?(release) do
    release.id
    |> Releases.get_release()
    |> Map.fetch!(:steps)
    |> status_of(:remove_previous_stack)
    |> Kernel.in(@final)
  end

  defp status_of(steps, type) do
    case Enum.find(steps, &(&1.type == type)) do
      %{status: status} -> status
      nil -> nil
    end
  end

  defp orchestrator, do: Homelab.Config.orchestrator()
end
