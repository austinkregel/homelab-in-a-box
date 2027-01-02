defmodule Homelab.Deployments.NoHealthcheckUpWindowReleaseTest do
  @moduledoc """
  Releases of containers without a healthcheck. A container counts as up once it has
  run `AwaitHealth.stable_ms/0` since it started, with no restart: on a first deploy (the
  release's AwaitHealth step) and on a replace of a network-namespace stack.

  Real releases drive the real `DockerEngine` against `Homelab.Test.NetnsDaemon`, which
  exits or restarts a new container the planned time after it starts. The window here is
  400ms, so an exit or restart 100ms after the start is inside it, as one 2 seconds after
  the start is inside the production 10 seconds.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases}
  alias Homelab.Test.NetnsDaemon

  setup :set_mox_global
  setup :verify_on_exit!

  @window_ms 400

  setup do
    insert(:user, role: :admin)

    previous =
      for key <- [
            :orchestrator,
            :docker_client,
            :ingress_proxy_ensurer,
            :await_health_interval_ms,
            :await_health_timeout_ms,
            :await_health_stable_ms
          ],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerEngine)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 5)
    Application.put_env(:homelab, :await_health_timeout_ms, 5_000)
    Application.put_env(:homelab, :await_health_stable_ms, @window_ms)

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

    %{daemon: daemon, tenant: insert(:tenant, slug: "media")}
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
    started = System.monotonic_time(:millisecond)
    ReleaseRunner.run(release.id, owner: "t")
    {Releases.get_release(release.id), System.monotonic_time(:millisecond) - started}
  end

  describe "a first deploy" do
    setup %{tenant: tenant} do
      app =
        insert(:deployment,
          tenant: tenant,
          app_template: template("whoami", image: "whoami:1"),
          domain: nil,
          status: :pending
        )

      %{app: app}
    end

    test "of a container that exits inside the window fails at once", ctx do
      NetnsDaemon.plan(ctx.daemon, ctx.app.id, %{exits_after_ms: 100})

      {:ok, release} = Deployments.deploy_release(ctx.app)
      {release, took_ms} = run(release)

      assert release.status == :rolled_back
      assert release.error_message =~ "did not come up: its container started and stopped again."
      assert took_ms < @window_ms * 2, "the exit was found #{took_ms}ms in, not at once"
    end

    test "of a container that restarts inside the window fails at once", ctx do
      NetnsDaemon.plan(ctx.daemon, ctx.app.id, %{restarts_after_ms: 100})

      {:ok, release} = Deployments.deploy_release(ctx.app)
      {release, took_ms} = run(release)

      assert release.status == :rolled_back
      assert release.error_message =~ "its container stopped and Docker started it again."
      assert took_ms < @window_ms * 2, "the restart was found #{took_ms}ms in, not at once"
    end

    test "of a container that runs through the window succeeds", ctx do
      {:ok, release} = Deployments.deploy_release(ctx.app)
      {release, took_ms} = run(release)

      assert release.status == :running,
             "the release settled #{release.status}: #{inspect(release.error_message)}"

      assert took_ms >= @window_ms
      app = Deployments.get_deployment!(ctx.app.id)

      assert %{state: "running"} =
               Enum.find(NetnsDaemon.containers(ctx.daemon), &(&1.id == app.external_id))
    end
  end

  describe "a redeploy of a network-namespace stack" do
    setup %{tenant: tenant} do
      donor =
        insert(:deployment,
          tenant: tenant,
          app_template: template("gluetun", image: "gluetun:1", netns_donor_kind: "gluetun"),
          domain: nil,
          status: :pending
        )

      children =
        for slug <- ["sonarr", "radarr"] do
          insert(:deployment,
            tenant: tenant,
            app_template: template(slug, image: "#{slug}:1"),
            domain: nil,
            network_parent_id: donor.id,
            status: :pending
          )
        end

      %{donor: donor, children: children}
    end

    defp run_stack(donor) do
      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(donor.id))
      run(release)
    end

    # The stack's containers, each running in the donor's live namespace.
    defp stack(ctx) do
      ids =
        for d <- [ctx.donor | ctx.children],
            do: Deployments.get_deployment!(d.id).external_id

      for id <- ids do
        assert NetnsDaemon.connected?(ctx.daemon, id),
               "#{id} is not in a live namespace: #{inspect(NetnsDaemon.containers(ctx.daemon))}"
      end

      assert Enum.sort(Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id)) == Enum.sort(ids)
      ids
    end

    test "whose new donor exits inside the window gives the previous stack back", ctx do
      assert {%{status: :running}, _} = run_stack(ctx.donor)
      before = stack(ctx)

      NetnsDaemon.plan(ctx.daemon, ctx.donor.id, %{exits_after_ms: 100})

      {release, _took_ms} = run_stack(ctx.donor)
      assert release.status == :rolled_back
      assert release.error_message =~ "exited"

      assert stack(ctx) == before
    end

    test "whose new donor runs through the window replaces the stack", ctx do
      assert {%{status: :running}, _} = run_stack(ctx.donor)
      [donor_before | _] = stack(ctx)

      {release, _took_ms} = run_stack(ctx.donor)

      assert release.status == :running,
             "the release settled #{release.status}: #{inspect(release.error_message)}"

      assert [donor_after | _] = stack(ctx)
      assert donor_after != donor_before
    end
  end
end
