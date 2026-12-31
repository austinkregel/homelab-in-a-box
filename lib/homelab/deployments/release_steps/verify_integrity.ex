defmodule Homelab.Deployments.ReleaseSteps.VerifyIntegrity do
  @moduledoc """
  The final adoption gate: confirm the managed replacement is actually healthy
  and *stays* healthy before the release is allowed to land `:running`.

  It polls the deployment's container like `AwaitHealth` (healthy if the template
  declares a healthcheck, else `running`), then holds a stability window and
  re-checks that the same run is still ready — so a crash-looping replacement, which
  Docker reports as `running` even while it waits to start it again, fails the gate
  (triggering the runner's reverse-order rollback which resumes the original).

  No `compensate/2`: checking creates nothing to undo.

  Config: `:verify_integrity_timeout_ms` (default 120_000),
  `:verify_integrity_stable_ms` (default 10_000).
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  require Logger

  alias Homelab.Deployments
  alias Homelab.Deployments.Access
  alias Homelab.Deployments.SpecBuilder

  @impl true
  def run(_step, ctx) do
    deployment_id = ctx.deployment.id
    deadline = System.monotonic_time(:millisecond) + timeout_ms()

    with {:ok, runs} <- poll_until_ready(deployment_id, deadline),
         :ok <- hold_stable(deployment_id, runs) do
      {:ok, %{"verified" => true}}
    end
  end

  # Returns the runs that were ready (the service status's `:runs`).
  defp poll_until_ready(deployment_id, deadline) do
    case ready(deployment_id) do
      {:ok, runs} ->
        {:ok, runs}

      :not_ready ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:integrity_failed, deployment_id, :not_ready}}
        else
          Process.sleep(interval_ms())
          poll_until_ready(deployment_id, deadline)
        end
    end
  end

  # Hold the stability window, then re-confirm readiness. A container that died or was
  # restarted during the window fails the gate.
  defp hold_stable(deployment_id, runs) do
    Process.sleep(stable_ms())

    case ready(deployment_id) do
      {:ok, ^runs} -> :ok
      _ -> {:error, {:integrity_failed, deployment_id, :unstable}}
    end
  end

  defp ready(deployment_id) do
    deployment = Deployments.get_deployment!(deployment_id)
    declares_hc? = SpecBuilder.declares_healthcheck?(Access.effective_health_check(deployment))

    case deployment.external_id do
      nil ->
        :not_ready

      external_id ->
        # Same rule as `AwaitHealth.ready?/2`, for the same reason: `:none` means the
        # driver could not report health, not that the workload is unhealthy. On Swarm,
        # where health was hardcoded `:none`, this made every adoption of a healthchecked
        # app fail its integrity check and roll the cutover back.
        with {:ok, service} <- orchestrator().get_service(external_id),
             true <- service_ready?(service, declares_hc?) do
          {:ok, Map.get(service, :runs, [])}
        else
          _ -> :not_ready
        end
    end
  end

  defp service_ready?(%{health: health}, true) when health != :none, do: health == :healthy
  defp service_ready?(service, _declares_hc?), do: Map.get(service, :state) == :running

  defp orchestrator, do: Homelab.Config.orchestrator()
  defp timeout_ms, do: Application.get_env(:homelab, :verify_integrity_timeout_ms, 120_000)
  defp interval_ms, do: Application.get_env(:homelab, :await_health_interval_ms, 3_000)
  defp stable_ms, do: Application.get_env(:homelab, :verify_integrity_stable_ms, 10_000)
end
