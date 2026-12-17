defmodule Homelab.Deployments.StartDeploymentResultTest do
  @moduledoc """
  `start_deployment/1` says which of its two paths it took: the deployment, reloaded,
  when it deployed the container itself; the release, when the deployment is a netns
  donor with containers in its namespace and its whole stack's release was planned.
  """

  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Release}

  setup :set_mox_global
  setup :verify_on_exit!

  test "a deployment started on its own comes back as the deployment" do
    deployment = insert(:deployment, status: :stopped)

    expect(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:ok, "container_1"} end)

    assert {:ok, %Deployment{id: id, status: :deploying, external_id: "container_1"}} =
             Deployments.start_deployment(deployment)

    assert id == deployment.id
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
