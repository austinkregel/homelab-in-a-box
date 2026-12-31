defmodule Homelab.Test.DeployedLabels do
  @moduledoc """
  The labels a container carries when it is deployed. It keeps them until it is replaced,
  so a test takes them before it changes the deployment.
  """

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, SpecBuilder}

  @doc "The labels a container of `deployment` gets when it is deployed as its row is now."
  @spec of(Deployment.t()) :: map()
  def of(%Deployment{id: id}) do
    {:ok, spec} =
      id
      |> Deployments.get_deployment!()
      |> Deployments.with_associations()
      |> SpecBuilder.build()

    spec.labels
  end
end
