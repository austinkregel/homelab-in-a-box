defmodule Homelab.Deployments.Reclaim do
  @moduledoc """
  Recovering deployments whose workload belongs to an orchestrator that is no longer the
  active one.

  Switching the orchestrator from Swarm to Engine strands every deployment created under
  Swarm. Its `external_id` is a Swarm SERVICE id, and the Engine driver looks that up as a
  container — `GET /containers/<service-id>/json` 404s, `list_services/0` (which filters on
  `homelab.managed=true`) cannot see the task containers either, and the reconciler marks a
  perfectly healthy deployment `:failed` with "Container not found". Meanwhile the workload
  is running fine, because Swarm is still maintaining it.

  ## Why this is a migration and not an adoption

  Pointing `external_id` at the running task container does not work. Swarm's own
  reconciler still owns that container: stop it and a new task replaces it within seconds,
  and every subsequent operation fights a controller that disagrees about desired state.
  There is no version of "adopt" that leaves two controllers in charge of one container.

  So the service is REMOVED and the workload recreated under the active orchestrator. The
  data survives because nothing touches the volumes — they are the same named volumes,
  referenced by name from a spec rebuilt out of the same deployment row.

  ## Ordering, which is the whole safety argument

  Plan the re-deploy, pull its image, remove the service, WAIT for its task containers to
  actually go, and only then deploy. All of it after the plan is one release
  (`Deployments.reclaim_release/1`), whose runner holds the deployment's lease from the
  pull through the deploy.

  Removing the service is the outage, so everything that would refuse the re-deploy
  refuses the plan (the spec build, and a release already driving the deployment that
  would not hand over), and the image is pulled before the removal. Either refusal leaves
  the service running.

  Deploying first would leave two containers alive at once: the Engine driver names its
  container `homelab_<tenant>_<app>` while a Swarm task is
  `homelab_<tenant>_<app>.1.<task-id>`, so the name-conflict path that normally replaces a
  container never triggers. Both would mount the same named volumes — two writers on one
  database or media library, which is a worse outcome than the downtime this costs. For
  the same reason a Reclaim release is not handed over to a release planned after it: a
  config save or a Start while it runs is refused. And before any Reclaim, every other
  release that would deploy a stranded deployment is refused (`stranded_among/1`, which
  `Deployments` asks before it plans one), so a Reclaim is the only release that moves it.

  ## Identity

  Matched on `external_id` against the live service list, and the task containers found via
  Docker's own `com.docker.swarm.service.id` label. Both are exact: no name reconstruction,
  no heuristic, nothing that can match the wrong workload. That matters because the
  operation removes things.

  Note the `homelab.*` labels are absent from Swarm-era task containers — they were written
  to the service and not the `ContainerSpec`, which is the bug that made this state
  invisible in the first place and is fixed for anything deployed since.
  """

  require Logger

  alias Homelab.Deployments
  alias Homelab.Deployments.Deployment
  alias Homelab.Docker.Client
  alias Homelab.Repo

  @doc """
  Every stranded deployment: `stranded_among/1` over all of them, with the template and
  tenant Settings names them by.
  """
  @spec stranded() :: {:ok, [map()]} | {:error, term()}
  def stranded do
    Deployment
    |> Repo.all()
    |> Repo.preload([:tenant, :app_template])
    |> stranded_among()
  end

  @doc """
  The deployments among `deployments` that are stranded on Swarm: Swarm is not the active
  orchestrator, and the deployment's `external_id` names a Swarm service that is still
  live, or one whose task containers are still there.

  The task containers count on their own. A Reclaim whose service was removed but whose
  tasks did not stop within its wait leaves exactly that, and those containers are still
  this deployment's workload, running on its volumes. Until they are gone only a Reclaim
  may deploy it.

  Each entry is `%{deployment:, service_id:, service_name:, containers:}`, with
  `service_name` nil once the service itself is gone.

  `{:ok, []}` without asking the daemon when Swarm is active (the driver that owns these
  workloads is the one in charge) or when no deployment names a workload. `{:ok, []}` too
  when the daemon is not part of a swarm: `GET /services` answers 503 there, and a
  deployment cannot be stranded on a swarm that does not exist. Any other answer the
  daemon cannot give is `{:error, reason}`: what it would have said is unknown, so it is
  not "not stranded".
  """
  @spec stranded_among([Deployment.t()]) :: {:ok, [map()]} | {:error, term()}
  def stranded_among(deployments) do
    candidates = Enum.filter(deployments, &is_binary(&1.external_id))

    cond do
      candidates == [] -> {:ok, []}
      swarm_active?() -> {:ok, []}
      true -> stranded_against_daemon(candidates)
    end
  end

  defp stranded_against_daemon(candidates) do
    case service_index() do
      {:ok, services} -> stranded_against(candidates, services)
      :no_swarm -> {:ok, []}
      {:error, _reason} = error -> error
    end
  end

  defp stranded_against(candidates, services) do
    Enum.reduce_while(candidates, {:ok, []}, fn deployment, {:ok, entries} ->
      service = Map.get(services, deployment.external_id)

      case task_containers(deployment.external_id) do
        {:ok, []} when is_nil(service) ->
          {:cont, {:ok, entries}}

        {:ok, containers} ->
          entry = %{
            deployment: deployment,
            service_id: deployment.external_id,
            service_name: service && service["name"],
            containers: containers
          }

          {:cont, {:ok, entries ++ [entry]}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  @doc """
  Says why a release was refused for a stranded deployment, and what to do about it:
  `{:stranded_on_swarm, deployment_id, service_id}` and `{:swarm_check_failed, reason}`,
  the refusals `Deployments` plans with. One text for every page that plans a release.
  """
  @spec refusal_message(
          {:stranded_on_swarm, integer(), String.t()}
          | {:swarm_check_failed, term()}
        ) ::
          String.t()
  def refusal_message({:stranded_on_swarm, _deployment_id, service_id}) do
    "it is still running as Docker Swarm service #{String.slice(service_id, 0, 12)}, and " <>
      "a container deployed beside it would share its volumes. Reclaim it under " <>
      "Settings › Import, which removes the Swarm service before it deploys."
  end

  def refusal_message({:swarm_check_failed, reason}) do
    "Docker could not say whether it is still running as a Swarm service " <>
      "(#{inspect(reason)}), so nothing was planned."
  end

  @doc """
  Migrates one stranded deployment onto the active orchestrator.

  Plans the release that does it (`Deployments.reclaim_release/1`): pull the image,
  remove the Swarm service (`ReleaseSteps.RemoveSwarmService`), wait for its tasks to stop
  (`ReleaseSteps.AwaitSwarmTasks`), then re-deploy from the deployment row. Returns
  `{:ok, release}` with nothing removed yet; the outcome is that release's.

  `{:error, {:redeploy_refused, reason}}` when the release would be refused, with nothing
  planned and the service left running.
  """
  def reclaim(%Deployment{external_id: nil}), do: {:error, :nothing_to_reclaim}

  def reclaim(%Deployment{} = deployment) do
    case Deployments.reclaim_release(deployment) do
      {:ok, release} ->
        Logger.info(
          "[reclaim] #{deployment.id}: release #{release.id} moves it off swarm service " <>
            deployment.external_id
        )

        {:ok, release}

      {:error, reason} ->
        {:error, {:redeploy_refused, reason}}
    end
  end

  @doc """
  The containers Docker says belong to a Swarm service.

  Via `com.docker.swarm.service.id`, which the daemon writes itself — the only label on a
  Swarm-era task container that identifies it, since ours never reached the `ContainerSpec`.
  """
  @spec task_containers(String.t()) :: {:ok, [map()]} | {:error, term()}
  def task_containers(service_id) do
    filters = Jason.encode!(%{"label" => ["com.docker.swarm.service.id=#{service_id}"]})

    case Client.get("/containers/json?all=true&filters=#{URI.encode(filters)}") do
      {:ok, containers} when is_list(containers) -> {:ok, containers}
      {:ok, other} -> {:error, {:unexpected_container_list, other}}
      {:error, _reason} = error -> error
    end
  end

  # `{:ok, %{service_id => %{"name" => ...}}}`, or `:no_swarm` when the daemon is not part
  # of a swarm: Docker documents 503 on `GET /services` as exactly that.
  defp service_index do
    case Client.get("/services") do
      {:ok, services} when is_list(services) ->
        {:ok,
         Map.new(services, fn service ->
           {service["ID"], %{"name" => get_in(service, ["Spec", "Name"])}}
         end)}

      {:ok, other} ->
        {:error, {:unexpected_service_list, other}}

      {:error, {:http_error, 503, _body}} ->
        :no_swarm

      {:error, _reason} = error ->
        error
    end
  end

  defp swarm_active?,
    do: Homelab.Config.orchestrator() == Homelab.Orchestrators.DockerSwarm
end
