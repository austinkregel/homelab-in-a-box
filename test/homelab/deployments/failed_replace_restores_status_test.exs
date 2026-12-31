defmodule Homelab.Deployments.FailedReplaceRestoresStatusTest do
  @moduledoc """
  A failed replace stops the previous container and starts it again before the deploy
  returns. The stop reaches the Docker event listener, which marks the row stopped or
  failed. Once the previous container is running again, the row has to say so, or the
  previous version runs with its row saying otherwise and its route cut.

  The orchestrator here stands in for DockerEngine: its deploy writes to the row what the
  listener writes when the previous container stops, then fails.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.ReleaseRunner

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    on_exit(fn -> Application.delete_env(:homelab, :ingress_proxy_ensurer) end)
    stub(Homelab.Mocks.Orchestrator, :pull, fn spec -> {:ok, "sha256:" <> spec.image} end)

    template =
      insert(:app_template,
        slug: "app",
        required_env: [],
        default_env: %{},
        volumes: [],
        ports: []
      )

    app =
      insert(:deployment,
        app_template: template,
        domain: nil,
        status: :running,
        external_id: "app-old"
      )

    %{app: app}
  end

  @failure {:replacement_not_proven, "app-new", {:unhealthy, "connection refused"}}

  # The previous container's stop, as the listener records it, then the failed deploy.
  defp deploy_failing_after_the_listener_wrote(app, status, error) do
    stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec ->
      {:ok, _} =
        Deployments.transition_status(app, status, [:running], error: error)

      {:error, @failure}
    end)
  end

  defp previous_container(state) do
    stub(Homelab.Mocks.Orchestrator, :get_service, fn "app-old" ->
      {:ok, %{id: "app-old", state: state, health: :none}}
    end)
  end

  defp row(app), do: Deployments.get_deployment!(app.id)

  test "a previous container running again gets its row back", %{app: app} do
    deploy_failing_after_the_listener_wrote(app, :failed, "Container exited with code 143")
    previous_container(:running)

    assert {:ok, release} = Deployments.reconverge_release(app)
    assert {:cancel, {:rolled_back, message}} = ReleaseRunner.run(release.id, owner: "t")
    assert message =~ "its new container was still unhealthy"
    assert message =~ "Its health check said: connection refused"

    app = row(app)
    assert app.status == :running
    assert app.external_id == "app-old"
    assert app.error_message == nil
  end

  test "a previous container that did not come back keeps what the listener wrote", %{
    app: app
  } do
    deploy_failing_after_the_listener_wrote(app, :stopped, nil)
    previous_container(:stopped)

    assert {:ok, release} = Deployments.reconverge_release(app)
    assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")

    app = row(app)
    assert app.status == :stopped
    assert app.external_id == "app-old"
  end

  test "a previous container the orchestrator cannot see is reported with the failure", %{
    app: app
  } do
    deploy_failing_after_the_listener_wrote(app, :stopped, nil)

    stub(Homelab.Mocks.Orchestrator, :get_service, fn "app-old" ->
      {:error, :daemon_unreachable}
    end)

    assert {:ok, release} = Deployments.reconverge_release(app)
    assert {:cancel, {:rolled_back, message}} = ReleaseRunner.run(release.id, owner: "t")
    assert message =~ "its new container was still unhealthy"
    assert message =~ "Its previous container could not be looked at: "
    assert message =~ "daemon_unreachable"
    assert row(app).status == :stopped
  end
end
