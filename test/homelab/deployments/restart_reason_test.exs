defmodule Homelab.Deployments.RestartReasonTest do
  @moduledoc """
  A failed restart comes back with the orchestrator's own reason, so the page that asked
  can say why: on Swarm that is the update's verdict (rolled back, paused, unplaceable).
  """

  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments

  setup :set_mox_global
  setup :verify_on_exit!

  test "a failed restart returns the orchestrator's reason" do
    deployment = insert(:deployment, status: :running, external_id: "svc_1")

    reason =
      {:update_not_completed, "svc_1", "rollback_paused", "update rolled back due to failure"}

    expect(Homelab.Mocks.Orchestrator, :restart, fn "svc_1" -> {:error, reason} end)

    assert {:error, ^reason} = Deployments.restart_deployment(deployment)
  end

  test "a failed restart leaves the deployment's status as it was" do
    deployment = insert(:deployment, status: :running, external_id: "svc_2")

    expect(Homelab.Mocks.Orchestrator, :restart, fn "svc_2" -> {:error, :timeout} end)

    assert {:error, :timeout} = Deployments.restart_deployment(deployment)
    assert Deployments.get_deployment!(deployment.id).status == :running
  end
end
