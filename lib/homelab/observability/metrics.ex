defmodule Homelab.Observability.Metrics do
  @moduledoc """
  The values HIAB's observable gauges read when metrics are exported.
  See `HomelabWeb.Telemetry.otlp_observations/0`.
  """

  @doc """
  One observation per deployment status, including the statuses no deployment is in,
  so an alert can tell zero from missing.
  """
  def deployments_by_status do
    for {status, count} <- Homelab.Deployments.count_by_status(),
        do: {count, %{status: status}}
  end
end
