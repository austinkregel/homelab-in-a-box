defmodule HomelabWeb.Api.V1.DeploymentJSON do
  alias Homelab.Deployments.{Deployment, Environment}

  def index(%{deployments: deployments}) do
    %{data: Enum.map(deployments, &data/1)}
  end

  def show(%{deployment: deployment}) do
    %{data: data(deployment)}
  end

  defp data(%Deployment{} = d) do
    %{
      id: d.id,
      status: d.status,
      domain: d.domain,
      external_id: d.external_id,
      tenant_id: d.tenant_id,
      app_template_id: d.app_template_id,
      env: env(d),
      last_reconciled_at: d.last_reconciled_at,
      error_message: d.error_message,
      inserted_at: d.inserted_at,
      updated_at: d.updated_at
    }
  end

  # The variables set on the deployment, without its template's defaults. A secret one has
  # no value here, and one that cannot be read says so.
  defp env(deployment) do
    for %{from: from} = row <- Environment.rows(deployment), from != :catalog, into: %{} do
      {row.key, variable(row)}
    end
  end

  defp variable(%{readable?: false, secret: secret?}), do: %{secret: secret?, readable: false}
  defp variable(%{secret: true}), do: %{secret: true}
  defp variable(%{value: value}), do: %{secret: false, value: value}
end
