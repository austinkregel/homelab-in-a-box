defmodule Homelab.Deployments.StartDeploymentResultTest do
  @moduledoc """
  `start_deployment/1` returns the release it planned: the deployment's own, or, for a
  netns donor with containers in its namespace, its whole stack's. Nothing is deployed
  until that release runs.
  """

  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Release}

  setup :set_mox_global
  setup :verify_on_exit!

  test "a deployment started on its own comes back as its own start release" do
    deployment = insert(:deployment, status: :stopped)

    expect(Homelab.Mocks.Orchestrator, :deploy, 0, fn _spec -> {:ok, "never"} end)

    assert {:ok, %Release{deployment_id: id, plan: %{"kind" => "start"}}} =
             Deployments.start_deployment(deployment)

    assert id == deployment.id
    assert %Deployment{status: :stopped, external_id: nil} = Deployments.get_deployment!(id)
  end

  test "a donor with containers in its namespace comes back as its stack's release" do
    tenant = insert(:tenant)

    donor_template =
      insert(:app_template,
        name: "Gluetun",
        slug: "gluetun-#{System.unique_integer([:positive])}",
        ports: [%{"internal" => 8000, "role" => "other"}],
        netns_donor_kind: "gluetun",
        exposure_mode: :service
      )

    donor =
      insert(:deployment,
        tenant: tenant,
        app_template: donor_template,
        domain: nil,
        status: :stopped,
        external_id: "gluetun_container"
      )

    child_template =
      insert(:app_template,
        name: "Sonarr",
        slug: "sonarr-#{System.unique_integer([:positive])}",
        ports: [%{"internal" => 8989, "role" => "web"}],
        exposure_mode: :public
      )

    {:ok, child} =
      Deployments.create_deployment(%{
        tenant_id: tenant.id,
        app_template_id: child_template.id,
        network_parent_id: donor.id,
        domain: "sonarr.example.com"
      })

    {:ok, _child} = Deployments.update_deployment(child, %{external_id: "sonarr_container"})

    expect(Homelab.Mocks.Orchestrator, :deploy, 0, fn _spec -> {:ok, "never"} end)

    assert {:ok, %Release{deployment_id: donor_id}} =
             Deployments.start_deployment(Deployments.get_deployment!(donor.id))

    assert donor_id == donor.id
  end
end
