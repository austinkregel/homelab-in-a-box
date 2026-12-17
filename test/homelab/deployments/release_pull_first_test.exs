defmodule Homelab.Deployments.ReleasePullFirstTest do
  @moduledoc """
  A release pulls every image it deploys before it stops or replaces anything, and its
  container steps run the images it pulled without asking the registry again. So a
  registry that cannot serve an image, or stops serving it part way through, fails the
  release while every previous container still runs.

  Real releases drive the real `DockerEngine` against `Homelab.Test.NetnsDaemon`.
  """
  use Homelab.DataCase, async: false

  # Several releases here fail on purpose; the runner logs the rollback.
  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases, ReleaseStep}
  alias Homelab.Deployments.ReleaseSteps.{AdoptContainer, DeployContainer}
  alias Homelab.Test.{NetnsDaemon, PulledImage}

  setup :set_mox_global
  setup :verify_on_exit!

  @registry_down {:http_error, 503, %{"message" => "registry unavailable"}}

  defmodule CutoverOps do
    @behaviour Homelab.Deployments.Migrate.ContainerOps

    @impl true
    def restart_policy(_id), do: {:ok, "unless-stopped"}
    @impl true
    def set_restart_policy(id, name),
      do: send(pid(), {:ops, :set_restart_policy, id, name}) && :ok

    @impl true
    def stop(id, _timeout), do: send(pid(), {:ops, :stop, id}) && :ok
    @impl true
    def start(id), do: send(pid(), {:ops, :start, id}) && :ok
    @impl true
    def env(_id), do: {:ok, %{}}
    @impl true
    def image_env(_image), do: {:ok, %{}}
    @impl true
    def port_bindings(_id), do: {:ok, []}

    defp pid, do: Application.get_env(:homelab, :release_pull_first_test_pid)
  end

  setup do
    insert(:user, role: :admin)

    previous =
      for key <- [
            :orchestrator,
            :docker_client,
            :ingress_proxy_ensurer,
            :await_health_interval_ms
          ],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerEngine)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:homelab, key, v)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)

    %{daemon: daemon, tenant: insert(:tenant, slug: "home")}
  end

  defp template(slug, attrs) do
    insert(
      :app_template,
      Keyword.merge(
        [
          slug: slug,
          image_origin: :registry,
          exposure_mode: :service,
          required_env: [],
          default_env: %{},
          volumes: [],
          ports: [],
          health_check: %{},
          resource_limits: %{}
        ],
        attrs
      )
    )
  end

  defp run(release) do
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  defp row(deployment), do: Deployments.get_deployment!(deployment.id)

  defp failed_step(release), do: Enum.find(release.steps, &(&1.status == :failed))

  describe "an app with a companion" do
    setup %{daemon: daemon, tenant: tenant} do
      db =
        insert(:deployment,
          tenant: tenant,
          app_template: template("db", image: "db:1"),
          domain: nil,
          status: :pending
        )

      app =
        insert(:deployment,
          tenant: tenant,
          app_template: template("app", image: "app:1"),
          domain: nil,
          status: :pending
        )

      # The stack as it runs before each test's release: brought up from nothing, so
      # `redeploy/1` replays it with its companion.
      {:ok, release} = Deployments.deploy_release(app, [db])
      assert run(release).status == :running

      %{
        app: app,
        db: db,
        before: %{app: row(app).external_id, db: row(db).external_id},
        log_before: NetnsDaemon.log(daemon)
      }
    end

    test "an app image that cannot be pulled fails the release before the companion is replaced",
         %{daemon: daemon, app: app, db: db, before: before, log_before: log_before} do
      NetnsDaemon.fail_pull(daemon, "app:1", @registry_down)

      {:ok, release} = Deployments.redeploy(row(app))
      release = run(release)

      assert release.status == :rolled_back

      assert %{type: :pull_image, resource_handle: %{"deployment_id" => app_id}} =
               failed_step(release)

      assert app_id == app.id

      # Nothing was stopped, removed or created.
      assert NetnsDaemon.log(daemon) == log_before
      assert row(db).external_id == before.db
      assert row(app).external_id == before.app
      assert %{state: "running"} = NetnsDaemon.named(daemon, service_name(db))
      assert %{state: "running"} = NetnsDaemon.named(daemon, service_name(app))
    end

    test "every image is pulled before the first container is created", %{
      daemon: daemon,
      app: app,
      db: db
    } do
      test_pid = self()
      pulls_before = length(NetnsDaemon.pulls(daemon))

      NetnsDaemon.on_create(daemon, db.id, fn ->
        send(
          test_pid,
          {:pulled_at_first_create, Enum.drop(NetnsDaemon.pulls(daemon), pulls_before)}
        )
      end)

      {:ok, release} = Deployments.redeploy(row(app))
      assert run(release).status == :running

      assert_received {:pulled_at_first_create, pulled}
      assert Enum.sort(pulled) == ["app:1", "db:1"]
    end

    test "a registry that goes away after the release pulled its images does not fail it", %{
      daemon: daemon,
      app: app,
      db: db,
      before: before
    } do
      pulls_before = length(NetnsDaemon.pulls(daemon))
      NetnsDaemon.fail_pull(daemon, "db:1", @registry_down, after: 1)
      NetnsDaemon.fail_pull(daemon, "app:1", @registry_down, after: 1)

      {:ok, release} = Deployments.redeploy(row(app))
      assert run(release).status == :running

      # Each image was asked of the registry once, by its pull step.
      assert daemon |> NetnsDaemon.pulls() |> Enum.drop(pulls_before) |> Enum.sort() ==
               ["app:1", "db:1"]

      assert row(app).external_id != before.app
      assert row(db).external_id != before.db
    end

    test "a tag that moved after the pull fails the app's deploy before its container is stopped",
         %{daemon: daemon, app: app, db: db, before: before} do
      # The companion is deployed first; by the time the app's container step runs, the
      # tag it pulled names another image.
      NetnsDaemon.on_create(daemon, db.id, fn -> NetnsDaemon.retag(daemon, "app:1") end)

      {:ok, release} = Deployments.redeploy(row(app))
      release = run(release)

      assert release.status == :rolled_back
      assert %{type: :app_container, reason_message: message} = failed_step(release)
      assert message =~ "image_changed_since_pull"

      assert row(app).external_id == before.app
      assert %{id: id, state: "running"} = NetnsDaemon.named(daemon, service_name(app))
      assert id == before.app
      refute {:stop, before.app} in NetnsDaemon.log(daemon)
    end
  end

  describe "a network-namespace stack" do
    setup %{tenant: tenant} do
      donor =
        insert(:deployment,
          tenant: tenant,
          app_template:
            template("vpn",
              image: "vpn:1",
              netns_donor_kind: "gluetun",
              health_check: %{"command" => "true"}
            ),
          domain: nil,
          status: :pending
        )

      child =
        insert(:deployment,
          tenant: tenant,
          app_template: template("sonarr", image: "sonarr:1"),
          domain: nil,
          network_parent_id: donor.id,
          status: :pending
        )

      {:ok, release} = Deployments.redeploy_netns_stack(row(donor))
      assert run(release).status == :running

      %{donor: donor, child: child}
    end

    test "a registry that goes away after the pull steps does not fail the stack", %{
      daemon: daemon,
      donor: donor,
      child: child
    } do
      pulls_before = length(NetnsDaemon.pulls(daemon))
      NetnsDaemon.fail_pull(daemon, "vpn:1", @registry_down, after: 1)
      NetnsDaemon.fail_pull(daemon, "sonarr:1", @registry_down, after: 1)

      {:ok, release} = Deployments.redeploy_netns_stack(row(donor))
      assert run(release).status == :running

      assert daemon |> NetnsDaemon.pulls() |> Enum.drop(pulls_before) == ["vpn:1", "sonarr:1"]
      assert NetnsDaemon.connected?(daemon, row(child).external_id)
      assert NetnsDaemon.overlap(daemon) == []
    end
  end

  describe "a container step" do
    setup %{tenant: tenant} do
      app =
        insert(:deployment,
          tenant: tenant,
          app_template: template("solo", image: "solo:1"),
          domain: nil,
          status: :pending
        )

      %{app: app}
    end

    test "in a release that pulled nothing for it fails without deploying", %{
      daemon: daemon,
      app: app
    } do
      {:ok, release} = Releases.plan_release(app, [%{type: :app_container}])
      step = %ReleaseStep{type: :app_container, resource_handle: %{}}

      assert {:error, {:deploy_failed, id, {:image_not_pulled_by_release, id}}} =
               DeployContainer.run(step, %{release: release, deployment: app})

      assert id == app.id
      assert NetnsDaemon.containers(daemon) == []
      assert NetnsDaemon.pulls(daemon) == []
      assert row(app).status == :failed
    end

    test "whose image changed after the pull fails without deploying", %{
      daemon: daemon,
      app: app
    } do
      release = PulledImage.release(app)

      app.app_template
      |> Ecto.Changeset.change(image: "solo:2")
      |> Repo.update!()

      step = %ReleaseStep{type: :app_container, resource_handle: %{}}

      assert {:error, {:deploy_failed, _id, {:spec_image_not_pulled, _, "solo:2", "solo:1"}}} =
               DeployContainer.run(step, %{release: release, deployment: row(app)})

      assert NetnsDaemon.containers(daemon) == []
      assert NetnsDaemon.pulls(daemon) == []
    end
  end

  describe "an adoption cutover" do
    setup %{tenant: tenant} do
      Application.put_env(:homelab, :container_ops, CutoverOps)
      Application.put_env(:homelab, :release_pull_first_test_pid, self())

      on_exit(fn ->
        Application.delete_env(:homelab, :container_ops)
        Application.delete_env(:homelab, :release_pull_first_test_pid)
      end)

      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template:
            template("adopted-app",
              source: "adopted",
              image: "myproject-app:latest",
              exposure_mode: :host
            ),
          domain: nil,
          status: :pending,
          external_id: nil
        )

      %{deployment: deployment}
    end

    test "deploys the image it pulled without asking the registry again", %{
      daemon: daemon,
      deployment: deployment
    } do
      NetnsDaemon.fail_pull(daemon, "myproject-app:latest", @registry_down, after: 1)

      step = %ReleaseStep{
        type: :adopt_container,
        resource_handle: %{"container" => "original", "targets" => [], "service" => "app"}
      }

      assert {:ok, %{"external_id" => new_id}} =
               AdoptContainer.run(step, %{release: nil, deployment: deployment})

      assert NetnsDaemon.pulls(daemon) == ["myproject-app:latest"]

      assert %{id: ^new_id, state: "running"} =
               NetnsDaemon.named(daemon, service_name(deployment))

      refute_received {:ops, :start, "original"}
    end
  end

  defp service_name(deployment) do
    {:ok, spec} =
      deployment |> row() |> Deployments.with_associations() |> Deployments.SpecBuilder.build()

    spec.service_name
  end
end
