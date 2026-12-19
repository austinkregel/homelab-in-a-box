defmodule Homelab.Observability.LogLabelsOnDeployTest do
  @moduledoc """
  While there is a stack, every path that deploys an app names the app on its log lines.
  The cutover of an adopted app is covered in `AdoptContainerTest`, with its fixtures.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.ReleaseStep
  alias Homelab.Deployments.ReleaseSteps.DeployContainer
  alias Homelab.Mocks.Orchestrator
  alias Homelab.Observability.Stack
  alias Homelab.Test.PulledImage

  setup do
    test_pid = self()

    stub(Orchestrator, :deploy, fn spec ->
      send(test_pid, {:deployed, spec})
      {:ok, "new"}
    end)

    :ok
  end

  defp stack!(enabled),
    do: Repo.insert!(%Stack{tenant_id: insert(:tenant).id, retention_days: 30, enabled: enabled})

  defp deploy_now do
    attrs = %{tenant_id: insert(:tenant).id, app_template_id: insert(:app_template).id}
    assert {:ok, _} = Deployments.deploy_now(attrs)
    assert_received {:deployed, spec}
    spec
  end

  defp run_release_step do
    deployment = insert(:deployment, status: :pending, external_id: nil)
    release = PulledImage.release(deployment)
    step = %ReleaseStep{type: :app_container, resource_handle: %{}}

    ctx = %{release: release, deployment: Deployments.get_deployment!(deployment.id)}
    assert {:ok, _} = DeployContainer.run(step, ctx)
    assert_received {:deployed, spec}
    spec
  end

  for {name, path} <- [{"an immediate deploy", :deploy_now}, {"a release", :run_release_step}] do
    test "#{name} names the app on its log lines" do
      deploy = fn ->
        case unquote(path) do
          :deploy_now -> deploy_now()
          :run_release_step -> run_release_step()
        end
      end

      stack = stack!(true)
      assert %{labels: labels, log_labels: [_ | _] = log_labels} = deploy.()
      assert log_labels -- Map.keys(labels) == []

      Repo.update!(Ecto.Changeset.change(stack, enabled: false))
      refute Map.has_key?(deploy.(), :log_labels)

      Repo.delete!(stack)
      refute Map.has_key?(deploy.(), :log_labels)
    end
  end
end
