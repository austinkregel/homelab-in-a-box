defmodule Homelab.Deployments.ReleaseSteps.GreenfieldTest do
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.ReleaseStep

  alias Homelab.Deployments.ReleaseSteps.{
    AwaitHealth,
    DeployContainer,
    ProvisionCredentials,
    PublishIngress
  }

  alias Homelab.Test.{DeployedLabels, PulledImage}

  setup :set_mox_global
  setup :verify_on_exit!

  defp clean_deployment do
    template = insert(:app_template, required_env: [], default_env: %{}, volumes: [], ports: [])
    insert(:deployment, app_template: template, external_id: nil)
  end

  defp ctx(deployment), do: %{release: nil, deployment: deployment}

  # A container step deploys the image its release pulled.
  defp pulled_ctx(deployment),
    do: %{release: PulledImage.release(deployment), deployment: deployment}

  defp step(handle), do: %ReleaseStep{resource_handle: handle}

  describe "ProvisionCredentials" do
    test "generates shared credentials once across app and companion targets" do
      app = clean_deployment()
      companion = clean_deployment()

      s =
        step(%{
          "specs" => [
            %{"key" => "DB_PASSWORD", "kind" => "password", "length" => 16},
            %{"key" => "DB_USER", "kind" => "literal", "value" => "appuser"}
          ],
          "targets" => [app.id, companion.id]
        })

      assert {:ok, handle} = ProvisionCredentials.run(s, ctx(app))
      assert "DB_PASSWORD" in handle["provisioned"]

      app_secrets = env_of(app)
      companion_secrets = env_of(companion)

      # Same value propagated to both; literal honored; password is non-trivial.
      assert app_secrets["DB_PASSWORD"] == companion_secrets["DB_PASSWORD"]
      assert app_secrets["DB_USER"] == "appuser"
      assert String.length(app_secrets["DB_PASSWORD"]) == 16

      # Idempotent: re-running reuses the same password.
      {:ok, _} = ProvisionCredentials.run(s, ctx(app))
      assert env_of(app)["DB_PASSWORD"] == app_secrets["DB_PASSWORD"]
    end
  end

  describe "DeployContainer" do
    test "deploys and records external_id on the deployment + handle" do
      app = clean_deployment()

      expect(Homelab.Mocks.Orchestrator, :deploy, fn %{image_id: "sha256:pulled"} ->
        {:ok, "ext-123"}
      end)

      assert {:ok, handle} = DeployContainer.run(step(%{}), pulled_ctx(app))
      assert handle["external_id"] == "ext-123"
      assert handle["deployment_id"] == app.id

      reloaded = Deployments.get_deployment!(app.id)
      assert reloaded.external_id == "ext-123"
      assert reloaded.status == :deploying
    end

    # `@deployable_from` is `[:pending, :deploying, :failed, :stopped]`, so a RUNNING
    # companion matches zero rows and the compare-and-set silently discards the id
    # `deploy/1` just returned. That is not a cosmetic loss: on DockerEngine the create
    # resolves the name conflict by stop + force-rm + create, so the id still on the row
    # names a container that no longer exists. `AwaitHealth` polls the corpse, times
    # out, and the rollback undeploys the container this step actually created — leaving
    # `{:stopped, nil}`, which `Reconciler.converge_one/2` skips forever.
    #
    # The reconciler's converge carries the same fallback. `record_external_id/2` rather than
    # `ensure_external_id/2`: the id from `deploy/1` is the workload we just made, and
    # the stale one must be overwritten, not preserved.
    test "records the new container id when a running target no-ops the transition" do
      app = clean_deployment()
      {:ok, _} = Deployments.update_deployment(app, %{external_id: "old-id", status: :running})
      app = Deployments.get_deployment!(app.id)

      expect(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:ok, "new-id"} end)

      assert {:ok, handle} = DeployContainer.run(step(%{}), pulled_ctx(app))
      assert handle["external_id"] == "new-id"

      reloaded = Deployments.get_deployment!(app.id)
      assert reloaded.external_id == "new-id"
      # Status untouched: the workload never stopped, so `:running` is still the truth.
      assert reloaded.status == :running
    end

    test "compensate undeploys and clears the external_id (no orphan)" do
      app = clean_deployment()
      {:ok, _} = Deployments.update_deployment(app, %{external_id: "ext-9", status: :deploying})
      expect(Homelab.Mocks.Orchestrator, :undeploy, fn "ext-9" -> :ok end)

      # The deployment had no container before the step ran.
      s =
        step(%{
          "external_id" => "ext-9",
          "deployment_id" => app.id,
          "previous_external_id" => nil,
          "previous_status" => "pending"
        })

      assert :ok = DeployContainer.compensate(s, ctx(app))
      assert Deployments.get_deployment!(app.id).external_id == nil
    end

    # `do_deploy/1` marked the row `:failed` on BOTH failure branches; the saga handler
    # marked it on neither, and the difference is not cosmetic. A row left `:pending`
    # with no `external_id` is a row `Reconciler.converge_one/2` returns from
    # immediately — so a failed saga deploy sat "pending" forever, with no convergence
    # path and nothing on the deployment page saying why.
    test "an orchestrator failure marks the deployment failed with the reason" do
      app = clean_deployment()
      expect(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:error, :image_not_found} end)

      assert {:error, {:deploy_failed, _id, :image_not_found}} =
               DeployContainer.run(step(%{}), pulled_ctx(app))

      reloaded = Deployments.get_deployment!(app.id)
      assert reloaded.status == :failed
      assert reloaded.error_message =~ "image_not_found"
    end

    # The other branch: the `with` had no `else` at all, so a spec-build error fell
    # straight through to the runner and never touched the row.
    test "a spec build failure marks the deployment failed with the reason" do
      template = insert(:app_template, required_env: ["MUST_HAVE_KEY"], default_env: %{})
      app = insert(:deployment, app_template: template, external_id: nil, status: :pending)

      assert {:error, {:spec_build_failed, {:missing_required_env, ["MUST_HAVE_KEY"]}}} =
               DeployContainer.run(step(%{}), ctx(app))

      reloaded = Deployments.get_deployment!(app.id)
      assert reloaded.status == :failed
      assert reloaded.error_message =~ "missing_required_env"
    end
  end

  describe "AwaitHealth" do
    test "returns healthy when the container reports running and healthy" do
      app = clean_deployment()
      {:ok, app} = Deployments.update_deployment(app, %{external_id: "ext-h"})

      stub(Homelab.Mocks.Orchestrator, :get_service, fn "ext-h" ->
        {:ok, %{id: "ext-h", state: :running, health: :healthy}}
      end)

      assert {:ok, %{"healthy" => true}} =
               AwaitHealth.run(step(%{"deployment_id" => app.id}), ctx(app))
    end

    test "times out when the container never becomes ready" do
      app = clean_deployment()
      {:ok, app} = Deployments.update_deployment(app, %{external_id: "ext-t"})

      Application.put_env(:homelab, :await_health_timeout_ms, 30)
      Application.put_env(:homelab, :await_health_interval_ms, 5)

      on_exit(fn ->
        Application.delete_env(:homelab, :await_health_timeout_ms)
        Application.delete_env(:homelab, :await_health_interval_ms)
      end)

      stub(Homelab.Mocks.Orchestrator, :get_service, fn _ ->
        {:ok, %{id: "ext-t", state: :pending, health: :starting}}
      end)

      assert {:error, {:health_timeout, _}} =
               AwaitHealth.run(step(%{"deployment_id" => app.id}), ctx(app))
    end
  end

  # This step attaches the WORKLOAD to the shared ingress network, and its compensation
  # detaches it. Both used to act on `homelab_<tenant>_<app>_net` — a network nothing was
  # ever on — so the moduledoc's promise that "a rolled-back release is never left
  # externally reachable" was false: Traefik kept routing to it.
  describe "PublishIngress" do
    test "attaches the app's container, and compensate detaches it" do
      app =
        insert(:deployment,
          app_template:
            insert(:app_template, required_env: [], default_env: %{}, volumes: [], ports: []),
          domain: "app.example.test",
          external_id: "container-x"
        )

      stub(Homelab.Mocks.Orchestrator, :get_service, fn "container-x" ->
        {:ok, %{labels: DeployedLabels.of(app)}}
      end)

      expect(Homelab.Mocks.Orchestrator, :publish, fn "container-x", _network -> :ok end)

      assert {:ok, %{"published" => true, "external_id" => "container-x"}} =
               PublishIngress.run(step(%{}), ctx(app))

      expect(Homelab.Mocks.Orchestrator, :unpublish, fn "container-x", _network -> :ok end)
      assert :ok = PublishIngress.compensate(step(%{"external_id" => "container-x"}), ctx(app))
    end

    # The access mode was changed after the release had created the container.
    test "fails for a container without the guard the access mode asks for" do
      app =
        insert(:deployment,
          exposure_mode_override: "public",
          domain: "app.example.test",
          external_id: "container-x"
        )

      labels = DeployedLabels.of(app)
      {:ok, app} = Deployments.update_deployment(app, %{exposure_mode_override: "private"})
      stub(Homelab.Mocks.Orchestrator, :get_service, fn _id -> {:ok, %{labels: labels}} end)

      assert PublishIngress.run(step(%{}), ctx(app)) ==
               {:error, {:publish_failed, app.id, :unguarded}}
    end

    test "publishes a guarded app that shares its hostname with a public one in its network" do
      template = insert(:app_template, required_env: [], default_env: %{}, ports: [])

      vpn =
        insert(:deployment,
          app_template: template,
          exposure_mode_override: "private",
          domain: "vpn.example.test",
          routed_port: 8000,
          external_id: "container-x"
        )

      insert(:deployment,
        tenant: vpn.tenant,
        app_template: template,
        network_parent_id: vpn.id,
        exposure_mode_override: "public",
        domain: "films.example.test",
        routed_port: 7878,
        additional_domains: [%{"host" => "vpn.example.test", "path_prefix" => "/api"}]
      )

      labels = DeployedLabels.of(vpn)
      stub(Homelab.Mocks.Orchestrator, :get_service, fn _id -> {:ok, %{labels: labels}} end)
      expect(Homelab.Mocks.Orchestrator, :publish, fn "container-x", _network -> :ok end)

      assert {:ok, %{"published" => true}} = PublishIngress.run(step(%{}), ctx(vpn))
    end

    test "compensation severs the container this step actually published" do
      # Even if the row has since been reset (which a rollback does), the handle still
      # names the container that was made reachable.
      app = clean_deployment()

      expect(Homelab.Mocks.Orchestrator, :unpublish, fn "stale-container", _network -> :ok end)

      assert :ok =
               PublishIngress.compensate(step(%{"external_id" => "stale-container"}), ctx(app))
    end
  end
end
