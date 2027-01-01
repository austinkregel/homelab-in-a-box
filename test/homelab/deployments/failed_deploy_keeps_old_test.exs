defmodule Homelab.Deployments.FailedDeployKeepsOldTest do
  @moduledoc """
  A failed release must not take down what was running before it started, and the
  deployment rows must keep naming the containers that are actually there.

  Every scenario here starts from a running stack, fails a release partway through, and
  checks what is left: which containers were removed, and what each row says.
  """
  use Homelab.DataCase, async: false

  # Each test fails a release on purpose; the runner logs the rollback.
  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases, ReleaseStep}
  alias Homelab.Deployments.ReleaseSteps.{AdoptContainer, DeployContainer}
  alias Homelab.Services.Reconciler
  alias Homelab.Test.PulledImage

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 5)

    on_exit(fn ->
      Application.delete_env(:homelab, :ingress_proxy_ensurer)
      Application.delete_env(:homelab, :await_health_interval_ms)
    end)

    :ok
  end

  defp template(slug, attrs \\ []) do
    insert(
      :app_template,
      Keyword.merge(
        [slug: slug, required_env: [], default_env: %{}, volumes: [], ports: []],
        attrs
      )
    )
  end

  defp pull_failure(image), do: {:pull_failed, image, :registry_unavailable}

  # A replacement that started and never became healthy: the deploy brought the previous
  # container back before it returned.
  defp not_proven(new_id), do: {:replacement_not_proven, new_id, {:unhealthy, nil}}

  # Deploys answer per deployment: a map of deployment id to the result its spec gets.
  # Pulls answer per image, and succeed unless `pulls` says otherwise. Every undeploy is
  # reported back to the test.
  defp stub_orchestrator(deploys, services, pulls \\ %{}) do
    test_pid = self()

    stub(Homelab.Mocks.Orchestrator, :pull, fn %{image: image} ->
      Map.get(pulls, image, {:ok, "sha256:" <> image})
    end)

    stub(Homelab.Mocks.Orchestrator, :deploy, fn spec ->
      Map.fetch!(deploys, String.to_integer(spec.deployment_id))
    end)

    stub(Homelab.Mocks.Orchestrator, :get_service, fn id ->
      case Map.fetch(services, id) do
        {:ok, :not_found} -> {:error, :not_found}
        {:ok, state} -> {:ok, %{id: id, state: state, health: :healthy}}
      end
    end)

    stub(Homelab.Mocks.Orchestrator, :undeploy, fn id ->
      send(test_pid, {:undeployed, id})
      :ok
    end)
  end

  defp row(deployment), do: Deployments.get_deployment!(deployment.id)

  defp stack_calls(acc \\ []) do
    receive do
      {:stack, call} -> stack_calls([call | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # In the reconciler's place, and tells `test_pid` which containers it is asked about.
  defp answer_about_routes(test_pid) do
    Process.register(self(), Reconciler)
    send(test_pid, :answering)
    answer_each(test_pid)
  end

  defp answer_each(test_pid) do
    receive do
      {:"$gen_call", from, {:close_unguarded_routes, starting}} ->
        if MapSet.size(starting) > 0,
          do: send(test_pid, {:stack, {:closed_before_start, Enum.sort(starting)}})

        GenServer.reply(from, {:ok, []})
    end

    answer_each(test_pid)
  end

  describe "rolling back a redeploy" do
    setup do
      tenant = insert(:tenant, slug: "home")

      app =
        insert(:deployment,
          tenant: tenant,
          app_template: template("app"),
          domain: nil,
          status: :running,
          external_id: "app-old"
        )

      db =
        insert(:deployment,
          tenant: tenant,
          app_template: template("db"),
          domain: nil,
          status: :running,
          external_id: "db-old"
        )

      # The release that brought the stack up, so `redeploy/1` replays it with its
      # companion.
      {:ok, previous} =
        Releases.plan_release(app, [
          %{type: :dependency_container, resource_handle: %{"deployment_id" => db.id}},
          %{type: :app_container}
        ])

      previous |> Ecto.Changeset.change(status: :running) |> Repo.update!()

      %{app: app, db: db}
    end

    # Each release here fails at the app's container step, after the companion was
    # re-created: the app's replacement is never proven, and the deploy brings its
    # previous container back. An app whose image cannot be pulled fails earlier, at its
    # `:pull_image` step, before the companion is touched (`ReleasePullFirstTest`).
    test "a companion it re-created keeps running when the old container is gone", %{
      app: app,
      db: db
    } do
      # The daemon replaced the database's container under the same name, so the only
      # database container left is the one this release created.
      stub_orchestrator(
        %{db.id => {:ok, "db-new"}, app.id => {:error, not_proven("app-new")}},
        %{"db-new" => :running, "db-old" => :not_found, "app-old" => :running}
      )

      assert {:ok, release} = Deployments.redeploy(app)
      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")

      refute_received {:undeployed, "db-new"}

      db = row(db)
      assert db.external_id == "db-new"
      assert db.status == :running

      # The app's previous container is running again, and its row names it.
      app = row(app)
      assert app.external_id == "app-old"
      assert app.status == :running
    end

    test "a companion whose old container still exists gets that container back", %{
      app: app,
      db: db
    } do
      stub_orchestrator(
        %{db.id => {:ok, "db-new"}, app.id => {:error, not_proven("app-new")}},
        %{"db-new" => :running, "db-old" => :running, "app-old" => :running}
      )

      assert {:ok, release} = Deployments.redeploy(app)
      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")

      assert_received {:undeployed, "db-new"}
      refute_received {:undeployed, "db-old"}

      db = row(db)
      assert db.external_id == "db-old"
      assert db.status == :running
    end

    test "a companion that had no container before the release is removed", %{
      app: app,
      db: db
    } do
      {:ok, _} = Deployments.update_deployment(db, %{status: :pending, external_id: nil})

      stub_orchestrator(
        %{db.id => {:ok, "db-new"}, app.id => {:error, not_proven("app-new")}},
        %{"db-new" => :running, "app-old" => :running}
      )

      assert {:ok, release} = Deployments.redeploy(app)
      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")

      assert_received {:undeployed, "db-new"}

      db = row(db)
      assert db.external_id == nil
      assert db.status == :stopped
    end

    test "a rollback that cannot tell whether the old container exists fails loudly", %{
      app: app,
      db: db
    } do
      stub_orchestrator(
        %{db.id => {:ok, "db-new"}, app.id => {:error, not_proven("app-new")}},
        %{"db-new" => :running}
      )

      stub(Homelab.Mocks.Orchestrator, :get_service, fn
        "db-old" -> {:error, :daemon_unreachable}
        id -> {:ok, %{id: id, state: :running, health: :healthy}}
      end)

      assert {:ok, release} = Deployments.redeploy(app)

      assert {:error, {:rollback_failed, reason}} = ReleaseRunner.run(release.id, owner: "t")
      assert {:previous_container_unknown, "db-old", :daemon_unreachable} = reason
      assert Releases.get_release(release.id).status == :rollback_failed

      refute_received {:undeployed, "db-new"}
      assert row(db).external_id == "db-new"
    end
  end

  describe "rolling back a network-namespace stack" do
    setup do
      tenant = insert(:tenant, slug: "media")

      donor =
        insert(:deployment,
          tenant: tenant,
          app_template:
            template("gluetun",
              netns_donor_kind: "gluetun",
              exposure_mode: :service,
              ports: [%{"internal" => 8000, "role" => "other"}]
            ),
          domain: nil,
          status: :running,
          external_id: "vpn-old"
        )

      child =
        insert(:deployment,
          tenant: tenant,
          app_template: template("sonarr", exposure_mode: :service),
          domain: nil,
          network_parent_id: donor.id,
          netns_parent_external_id: "vpn-old",
          status: :running,
          external_id: "sonarr-old"
        )

      %{donor: donor, child: child}
    end

    # The donor's replacement was proven, but the stack's previous containers were set
    # aside, not removed, so the whole previous stack comes back: the donor first, then
    # the child, which joins the namespace the donor is running with again.
    test "a child that fails after the donor was re-created gives the previous stack back",
         %{donor: donor, child: child} do
      test_pid = self()

      stub_orchestrator(
        %{
          donor.id => {:ok, "vpn-new"},
          child.id => {:error, {:replacement_not_proven, "sonarr-new", {:unhealthy, nil}}}
        },
        %{"vpn-new" => :running, "vpn-old" => :running, "sonarr-old" => :running}
      )

      stub(Homelab.Mocks.Orchestrator, :set_aside_record, fn id ->
        {:ok,
         %{"id" => id, "name" => id, "restart_policy" => %{"Name" => "no"}, "running" => true}}
      end)

      stub(Homelab.Mocks.Orchestrator, :set_aside, fn %{"id" => id} ->
        send(test_pid, {:stack, {:set_aside, id}})
        :ok
      end)

      stub(Homelab.Mocks.Orchestrator, :reinstate, fn %{"id" => id} ->
        send(test_pid, {:stack, {:reinstated, id}})
        :ok
      end)

      start_supervised!({Task, fn -> answer_about_routes(test_pid) end})
      assert_receive :answering

      assert {:ok, release} = Deployments.redeploy_netns_stack(donor)
      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")

      # Once for the whole stack: each answer can take half a minute, and it is down meanwhile.
      assert stack_calls() == [
               {:set_aside, "sonarr-old"},
               {:set_aside, "vpn-old"},
               {:closed_before_start, ["sonarr-old", "vpn-old"]},
               {:reinstated, "vpn-old"},
               {:reinstated, "sonarr-old"}
             ]

      donor = row(donor)
      assert donor.external_id == "vpn-old"
      assert donor.status == :running

      child = row(child)
      assert child.external_id == "sonarr-old"
      assert child.netns_parent_external_id == "vpn-old"
    end
  end

  describe "a config change whose pull fails" do
    test "leaves the row naming the container that is still running" do
      deployment =
        insert(:deployment,
          app_template: template("web", image: "web:latest"),
          domain: nil,
          status: :running,
          external_id: "web-old"
        )

      # No deploy is answered: the release fails at the pull, before the container step.
      stub_orchestrator(
        %{},
        %{"web-old" => :running},
        %{"web:latest" => {:error, pull_failure("web:latest")}}
      )

      assert {:ok, release} = Deployments.reconverge_release(deployment)
      assert {:cancel, {:rolled_back, message}} = ReleaseRunner.run(release.id, owner: "t")
      assert message =~ "pull_failed"

      refute_received {:undeployed, _}

      deployment = row(deployment)
      assert deployment.external_id == "web-old"
      assert deployment.status == :running
    end

    test "a deployment that never had a container is still marked failed" do
      deployment =
        insert(:deployment,
          app_template: template("fresh", image: "fresh:latest"),
          domain: nil,
          status: :pending,
          external_id: nil
        )

      stub_orchestrator(%{}, %{}, %{"fresh:latest" => {:error, pull_failure("fresh:latest")}})

      assert {:ok, release} = Deployments.deploy_release(deployment)
      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")

      deployment = row(deployment)
      assert deployment.status == :failed
      assert deployment.external_id == nil
      assert deployment.error_message =~ "pull_failed"
    end
  end

  describe "DeployContainer records what the row named before it deployed" do
    # A step re-run after a crash finds the row already naming the container its first
    # attempt created. The previous container is the one it recorded the first time.
    test "a re-run keeps the previous container recorded on its first attempt" do
      deployment =
        insert(:deployment,
          app_template: template("rerun"),
          domain: nil,
          status: :running,
          external_id: "first-attempt"
        )

      stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:ok, "second-attempt"} end)

      step = %ReleaseStep{
        type: :app_container,
        resource_handle: %{
          "previous_external_id" => "before-release",
          "previous_status" => "running"
        }
      }

      assert {:ok, handle} =
               DeployContainer.run(step, %{
                 release: PulledImage.release(deployment),
                 deployment: deployment
               })

      assert handle["previous_external_id"] == "before-release"
      assert handle["previous_status"] == "running"
      assert handle["external_id"] == "second-attempt"
    end

    test "a step completed without a record of the previous container refuses to guess" do
      deployment =
        insert(:deployment, app_template: template("legacy"), status: :running)

      step = %ReleaseStep{
        type: :app_container,
        resource_handle: %{"external_id" => "made", "deployment_id" => deployment.id}
      }

      assert {:error, {:previous_container_not_recorded, "made"}} =
               DeployContainer.compensate(step, %{deployment: deployment})
    end
  end

  describe "an adoption cutover that fails after stopping the original" do
    defmodule FailingStartOps do
      @behaviour Homelab.Deployments.Migrate.ContainerOps

      @impl true
      def restart_policy(_id), do: {:ok, "unless-stopped"}
      @impl true
      def set_restart_policy(id, name), do: send(pid(), {:set_restart_policy, id, name}) && :ok
      @impl true
      def stop(id, _timeout), do: send(pid(), {:stop, id}) && :ok
      @impl true
      def start(id) do
        send(pid(), {:start, id})
        {:error, :start_refused}
      end

      @impl true
      def env(_id), do: {:ok, %{}}
      @impl true
      def image_env(_image), do: {:ok, %{}}
      @impl true
      def port_bindings(_id), do: {:ok, []}

      defp pid, do: Application.get_env(:homelab, :failed_cutover_test_pid)
    end

    setup do
      Application.put_env(:homelab, :container_ops, FailingStartOps)
      Application.put_env(:homelab, :failed_cutover_test_pid, self())

      on_exit(fn ->
        Application.delete_env(:homelab, :container_ops)
        Application.delete_env(:homelab, :failed_cutover_test_pid)
      end)

      deployment =
        insert(:deployment,
          app_template:
            template("adopted-app", source: "adopted", image: "app:1", exposure_mode: :host),
          status: :pending,
          external_id: nil
        )

      %{deployment: deployment}
    end

    test "tries to resume the original and reports both failures", %{deployment: deployment} do
      stub(Homelab.Mocks.Orchestrator, :pull, fn _spec -> {:ok, "sha256:app"} end)
      stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:error, :create_failed} end)

      step = %ReleaseStep{
        type: :adopt_container,
        resource_handle: %{"container" => "original", "targets" => [], "service" => "app"}
      }

      assert {:error, {:original_not_resumed, "original", :start_refused, cutover_failure}} =
               AdoptContainer.run(step, %{release: nil, deployment: deployment})

      assert {:adopt_deploy_failed, _, :create_failed} = cutover_failure

      assert_received {:stop, "original"}
      assert_received {:set_restart_policy, "original", "unless-stopped"}
      assert_received {:start, "original"}
    end
  end
end
