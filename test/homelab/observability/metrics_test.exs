defmodule Homelab.Observability.MetricsTest do
  use Homelab.DataCase, async: true

  import Homelab.Factory

  alias Homelab.Deployments.Deployment
  alias Homelab.Observability.Metrics

  test "deployments_by_status/0 reports every status, at zero when no deployment has it" do
    insert(:deployment, status: :failed)
    insert(:deployment, status: :running)
    insert(:deployment, status: :running)

    observed =
      Map.new(Metrics.deployments_by_status(), fn {count, %{status: s}} -> {s, count} end)

    assert Enum.sort(Map.keys(observed)) == Enum.sort(Ecto.Enum.values(Deployment, :status))
    assert %{failed: 1, running: 2, pending: 0, stopped: 0} = observed
  end
end
