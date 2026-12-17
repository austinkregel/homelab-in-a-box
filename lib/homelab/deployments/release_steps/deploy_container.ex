defmodule Homelab.Deployments.ReleaseSteps.DeployContainer do
  @moduledoc """
  Deploys a deployment's container via the orchestrator. Registered for both
  `:dependency_container` (the companion, identified by
  `resource_handle["deployment_id"]`) and `:app_container` (the release's own
  `ctx.deployment`).

  Generate-once credentials for the deployment are merged into the spec's env at
  deploy time, so the same values provisioned earlier reach the container. The
  resulting container id is stored on `deployments.external_id` (where the
  reconciler's steady-state path already expects it) and in the step handle.

  It deploys the image the release's `:pull_image` step pulled for the deployment, by
  the id that step recorded, and does not pull again. A release with no completed pull
  for the deployment, or one that pulled a different image from the one the spec names
  now, fails the step before the orchestrator is asked to replace anything. So does a
  container an earlier network-namespace stack swap left behind for the deployment and
  that still cannot be removed (`RemovePreviousStack.remove_left_behind/1`): the deploy
  would take it for an interrupted replace and put it back.

  Before deploying, it records on the step which container the row named and its
  status. `compensate/2` uses that to give the deployment back what it had: a
  rolled-back release removes a container it created from nothing, and never takes
  down one that was running before it started. See `compensate/2`.

  Both failure branches mark a deployment with no container `:failed`. That is not
  cosmetic: a row left `:pending` with no `external_id` is a row the reconciler skips
  forever (`converge_one/2` returns on `external_id: nil`), so a saga deploy that
  failed to build a spec or failed at the orchestrator would sit "pending" with no
  convergence path and no error on the page.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  require Logger

  alias Homelab.Deployments
  alias Homelab.Deployments.{Releases, SpecBuilder}
  alias Homelab.Deployments.ReleaseSteps.{PullImage, RemovePreviousStack, SetAsideStack}

  @deployable_from [:pending, :deploying, :failed, :stopped]

  @impl true
  def run(step, ctx) do
    deployment = load_target(step, ctx)
    lease = [lease: ctx[:lease_owner]]
    previous = record_previous(step, deployment, lease)

    case SpecBuilder.build(deployment) do
      {:ok, spec} ->
        with {:ok, spec} <- put_pulled_image(spec, Map.get(ctx, :release), deployment.id),
             :ok <- RemovePreviousStack.remove_left_behind([deployment.id]) do
          spec = Map.put(spec, :on_wait, &Releases.record_step_note(step, &1, lease))
          deploy(spec, ctx, deployment, previous)
        else
          {:error, reason} ->
            mark_failed(deployment, reason)
            {:error, {:deploy_failed, deployment.id, reason}}
        end

      # `SpecBuilder.build/1` failed. This had no error branch, so the error fell
      # straight through to the runner and the deployment row was left `:pending` —
      # and `Reconciler.converge_one/2` returns immediately for a row with no
      # `external_id`, so nothing ever moved it again. `do_deploy/1` set `:failed`
      # here; losing that on the saga path is how a deployment becomes permanently
      # invisible instead of visibly broken.
      {:error, reason} ->
        mark_failed(deployment, reason)
        {:error, {:spec_build_failed, reason}}
    end
  end

  # The image this release's `:pull_image` step pulled for the deployment, so the deploy
  # runs it without asking the registry again. See `ReleaseSteps.PullImage`.
  defp put_pulled_image(spec, release, deployment_id) do
    case PullImage.pulled(release, deployment_id) do
      {:ok, %{image: image, image_id: image_id}} when image == spec.image ->
        {:ok, Map.put(spec, :image_id, image_id)}

      {:ok, %{image: pulled}} ->
        {:error, {:spec_image_not_pulled, deployment_id, spec.image, pulled}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp deploy(spec, ctx, deployment, previous) do
    # Secrets are merged by `SpecBuilder.build_env/5` now, so every deploy path gets
    # them — including the imperative `start_deployment/1`/`recreate_deployment/1`
    # pair, which used to drop them because this merge lived here rather than at the
    # seam.
    spec =
      if SetAsideStack.set_aside?(Map.get(ctx, :release), deployment.id),
        do: Map.put(spec, :previous_set_aside, true),
        else: spec

    case orchestrator().deploy(spec) do
      {:ok, external_id} ->
        case Deployments.transition_status(deployment, :deploying, @deployable_from,
               external_id: external_id
             ) do
          {:ok, _} ->
            :ok

          # The guard did not match, so the id went nowhere. A RUNNING target is the
          # ordinary case — redeploying a stack whose companion never stopped, which
          # is every netns donor and every shared datastore — and `:running` is not in
          # `@deployable_from` because a live workload's status should not be dragged
          # back to `:deploying`.
          #
          # The ID still has to land. On DockerEngine `deploy/1` replaces the
          # container and removes the previous one once the new one is proven, so the
          # id already on the row names a container that no longer exists:
          # `AwaitHealth` polls the corpse, times out, and the rollback undeploys the
          # container this step DID create, leaving `{:stopped, nil}` — which
          # `Reconciler.converge_one/2` skips forever. Same fallback
          # `start_deployment/1` and the reconciler's converge already carry.
          #
          # `record_external_id/2`, not `ensure_external_id/2`: the id from `deploy/1`
          # is the workload we just created and is authoritative over the stale one.
          {:noop, _} ->
            Deployments.record_external_id(deployment, external_id)
        end

        record_netns_parent(deployment, spec)

        Logger.info("[deploy_container] deployed #{deployment.id} -> #{external_id}")

        {:ok,
         Map.merge(previous, %{
           "kind" => "container",
           "external_id" => external_id,
           "deployment_id" => deployment.id
         })}

      {:error, reason} ->
        mark_failed(deployment, reason)

        case restore_status_if_running(deployment, previous) do
          :ok ->
            {:error, {:deploy_failed, deployment.id, reason}}

          {:error, restore_reason} ->
            {:error, {:deploy_failed, deployment.id, reason, restore_reason}}
        end
    end
  end

  # What the row named before this step deployed anything: the container compensation
  # has to give the deployment back. Persisted on the step BEFORE the deploy, because a
  # step re-run after a crash finds the row already naming the container its first
  # attempt created, and recording that would make the rollback treat the release's own
  # container as the one that was there before.
  defp record_previous(step, deployment, lease) do
    case step.resource_handle do
      %{"previous_external_id" => id, "previous_status" => status} = handle ->
        %{
          "previous_external_id" => id,
          "previous_status" => status,
          "previous_error_message" => handle["previous_error_message"]
        }

      _ ->
        previous = %{
          "previous_external_id" => deployment.external_id,
          "previous_status" => to_string(deployment.status),
          "previous_error_message" => deployment.error_message
        }

        _ = Releases.record_step_handle(step, previous, lease)
        previous
    end
  end

  @doc """
  Records a deploy that failed on the deployment row, in the shape `do_deploy/1` wrote:
  a terminal status plus the reason, so the failure is legible on the deployment page
  and not only in the release's step row. `ReleaseSteps.PullImage` uses it for a pull
  that fails before this step runs.

  Only for a deployment with no container. One that has a container keeps naming it:
  every failure here happens before the orchestrator replaces anything (a spec that
  will not build, an image that will not pull), or else inside a replace, which brings
  the old container back before it returns (see `restore_status_if_running/2`). The
  failure itself is on the release, the Activity log and the rollback notification.
  """
  def mark_failed(%{external_id: nil} = deployment, reason) do
    _ = Deployments.update_status(deployment, :failed, error: inspect(reason))
    :ok
  end

  def mark_failed(_deployment, _reason), do: :ok

  # A failed replace stops the previous container and starts it again before the deploy
  # returns: DockerEngine restarts the container, Docker Swarm rolls the service back to
  # its previous spec. The stop reaches the Docker event listener, which marks the row
  # stopped or failed, and nothing else moves it back: the listener's `start` only moves
  # a `:pending` row, and the reconciler promotes only `:pending` and `:deploying` rows
  # to `:running`. Without this the previous version would be running while its row said
  # otherwise, and the ingress invariant, which follows the row, would keep its route cut.
  #
  # Only once the orchestrator reports the previous container running. One it could not
  # bring back keeps whatever the listener wrote, which is then true.
  defp restore_status_if_running(deployment, %{"previous_external_id" => id} = previous)
       when is_binary(id) do
    case orchestrator().get_service(id) do
      {:ok, %{state: :running}} ->
        case Deployments.update_deployment(Deployments.get_deployment!(deployment.id), %{
               status: String.to_existing_atom(previous["previous_status"]),
               error_message: previous["previous_error_message"]
             }) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:restore_row_failed, deployment.id, reason}}
        end

      {:ok, _not_running} ->
        :ok

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        {:error, {:previous_container_unknown, id, reason}}
    end
  end

  defp restore_status_if_running(_deployment, _previous), do: :ok

  @doc """
  Gives the deployment back the container it had before this step ran.

    * It had none: the container this step created is removed and the row cleared.
    * The deploy updated that container in place (same id): nothing is removed.
    * The previous container still exists: this step's container is removed and the
      row points at the previous one again.
    * The previous container is gone, replaced by this step's container under the same
      name: this step's container stays. Removing it would leave the deployment with
      nothing running, so the row keeps naming it.

  When the orchestrator cannot say whether the previous container exists, compensation
  fails and the release settles `:rollback_failed`, with nothing removed.

  A member of a network-namespace stack whose previous container `SetAsideStack` set
  aside is left to that step: it brings the whole previous stack back in order, donor
  first, or keeps the new one once `RemovePreviousStack` has run.
  """
  @impl true
  def compensate(step, ctx) do
    case step.resource_handle do
      %{"external_id" => external_id, "deployment_id" => deployment_id} = handle
      when is_binary(external_id) ->
        if SetAsideStack.set_aside?(Map.get(ctx, :release), deployment_id),
          do: :ok,
          else: give_back(handle, external_id, Deployments.get_deployment(deployment_id))

      _ ->
        :ok
    end
  end

  defp give_back(%{"previous_external_id" => nil}, created, deployment) do
    _ = orchestrator().undeploy(created)
    restore_row(deployment, %{status: :stopped, external_id: nil})
  end

  defp give_back(%{"previous_external_id" => created} = handle, created, deployment),
    do: restore_row(deployment, previous_row(handle))

  defp give_back(%{"previous_external_id" => previous} = handle, created, deployment) do
    case orchestrator().get_service(previous) do
      {:ok, _service} ->
        _ = orchestrator().undeploy(created)
        restore_row(deployment, previous_row(handle))

      {:error, :not_found} ->
        Logger.info(
          "[deploy_container] kept #{created}: it replaced #{previous}, which no longer exists"
        )

        :ok

      {:error, reason} ->
        {:error, {:previous_container_unknown, previous, reason}}
    end
  end

  defp give_back(_handle, created, _deployment),
    do: {:error, {:previous_container_not_recorded, created}}

  defp previous_row(handle) do
    %{
      status: String.to_existing_atom(handle["previous_status"]),
      external_id: handle["previous_external_id"]
    }
  end

  defp restore_row({:ok, deployment}, attrs) do
    case Deployments.update_deployment(deployment, attrs) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:restore_row_failed, deployment.id, reason}}
    end
  end

  defp restore_row(_missing, _attrs), do: :ok

  # Which donor CONTAINER this child was actually created against. The child's create
  # payload embeds that id, so once the donor is re-created the child cannot be started
  # again — recording it here is what lets the reconciler notice, since nothing about
  # the child's own row changes when the donor moves.
  defp record_netns_parent(deployment, %{netns_child: true, network: "container:" <> parent_id}) do
    Deployments.update_deployment(deployment, %{netns_parent_external_id: parent_id})
  end

  defp record_netns_parent(_deployment, _spec), do: :ok

  defp load_target(step, ctx) do
    case Map.get(step.resource_handle, "deployment_id") do
      nil -> Deployments.get_deployment!(ctx.deployment.id)
      id -> Deployments.get_deployment!(id)
    end
  end

  defp orchestrator, do: Homelab.Config.orchestrator()
end
