defmodule Homelab.Deployments.NetnsDonorPathsTest do
  @moduledoc """
  The paths outside a stack release that replace or deploy a member of a
  network-namespace stack: starting a donor, a container whose first start fails, and
  the previous containers a finished stack swap could not remove.

  Real deploys drive the real `DockerEngine` against `Homelab.Test.NetnsDaemon`, which
  models what a real daemon does to a child when its donor stops or goes: the child
  keeps running with no network until it is started again in a running donor.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Netns, ReleaseRunner, Releases}
  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Services.ActivityLog
  alias Homelab.Test.NetnsDaemon

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)

    previous =
      for key <- [
            :orchestrator,
            :docker_client,
            :ingress_proxy_ensurer,
            :await_health_interval_ms,
            :await_health_timeout_ms
          ],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerEngine)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    # A container still not healthy at this deadline has failed.
    Application.put_env(:homelab, :await_health_timeout_ms, 200)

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

    %{daemon: daemon}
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

  # A donor with two children, brought up from nothing by a stack release.
  defp up_stack(%{daemon: daemon}) do
    tenant = insert(:tenant, slug: "media")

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

    assert run_stack(donor).status == :running
    stack = snapshot(daemon, donor, children)
    assert Enum.all?([stack.donor | stack.children], &NetnsDaemon.connected?(daemon, &1))

    %{donor: donor, children: children, before: stack}
  end

  defp run_stack(donor) do
    {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(donor.id))
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  defp run_release(release) do
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  # Runs whatever release is now driving `deployment_id`, the way the release queue
  # would. Returns it, or nil when nothing was planned.
  defp run_driving_release(deployment_id) do
    case Releases.active_release_driving(deployment_id) do
      nil ->
        nil

      release ->
        ReleaseRunner.run(release.id, owner: "t")
        Releases.get_release(release.id)
    end
  end

  # The container id each row names, checked against the daemon.
  defp snapshot(daemon, donor, children) do
    ids =
      for d <- [donor | children] do
        row = Deployments.get_deployment!(d.id)
        assert %{id: id} = Enum.find(NetnsDaemon.containers(daemon), &(&1.id == row.external_id))
        id
      end

    %{donor: hd(ids), children: tl(ids)}
  end

  # Every member runs in the donor's live namespace, each child's row names the donor it
  # joined, only the stack's own containers are on the host, and no two containers of one
  # deployment ever ran together.
  defp assert_stack_serving(daemon, donor, children) do
    stack = snapshot(daemon, donor, children)

    for id <- [stack.donor | stack.children] do
      assert NetnsDaemon.connected?(daemon, id),
             "#{id} is not in a live namespace: #{inspect(NetnsDaemon.containers(daemon))}"
    end

    for child <- children,
        do: assert(Deployments.get_deployment!(child.id).netns_parent_external_id == stack.donor)

    assert Enum.map(NetnsDaemon.containers(daemon), & &1.id) |> Enum.sort() ==
             Enum.sort([stack.donor | stack.children])

    assert Netns.stale_children() == []
    assert NetnsDaemon.overlap(daemon) == []
    stack
  end

  describe "a finished stack release" do
    setup :up_stack

    test "is each member's release, and each health check still names its member", ctx do
      members = [ctx.donor.id | Enum.map(ctx.children, & &1.id)]
      release = Releases.driving_release(ctx.donor.id)

      for id <- members do
        assert Enum.map(Releases.list_releases_for_deployment(id), & &1.id) == [release.id]
      end

      checked =
        for %{type: :await_health} = step <- release.steps do
          assert step.status == :completed
          step.resource_handle["deployment_id"]
        end

      assert Enum.sort(checked) == Enum.sort(members)
    end
  end

  describe "starting a donor that has containers in its namespace" do
    setup :up_stack

    test "whose container stopped replaces the whole stack", ctx do
      {:ok, _} = NetnsDaemon.stop_container(ctx.daemon, ctx.before.donor)
      {:ok, donor} = Deployments.update_status(ctx.donor, :failed, error: "exited")

      assert {:ok, _} = Deployments.start_deployment(donor)
      release = run_driving_release(donor.id)

      stack = assert_stack_serving(ctx.daemon, ctx.donor, ctx.children)
      assert stack.donor != ctx.before.donor
      assert %{status: :running} = release
    end

    test "that the operator stopped replaces the whole stack", ctx do
      {:ok, donor} = Deployments.stop_deployment(Deployments.get_deployment!(ctx.donor.id))

      assert {:ok, _} = Deployments.start_deployment(donor)
      release = run_driving_release(donor.id)

      assert_stack_serving(ctx.daemon, ctx.donor, ctx.children)
      assert %{status: :running} = release
    end

    test "that is running replaces the whole stack", ctx do
      {:ok, donor} = Deployments.update_status(ctx.donor, :failed, error: "unhealthy")

      assert {:ok, _} = Deployments.recreate_deployment(donor)
      release = run_driving_release(donor.id)

      stack = assert_stack_serving(ctx.daemon, ctx.donor, ctx.children)
      assert stack.donor != ctx.before.donor
      assert %{status: :running} = release
    end

    test "whose replacement fails gives the previous stack back", ctx do
      {:ok, donor} = Deployments.update_status(ctx.donor, :failed, error: "unhealthy")
      NetnsDaemon.plan(ctx.daemon, donor.id, %{health: ["starting", "unhealthy"]})

      started = Deployments.start_deployment(donor)
      release = run_driving_release(donor.id)

      for id <- [ctx.before.donor | ctx.before.children] do
        assert NetnsDaemon.connected?(ctx.daemon, id),
               "#{id} is not in a live namespace: #{inspect(NetnsDaemon.containers(ctx.daemon))}"
      end

      assert snapshot(ctx.daemon, ctx.donor, ctx.children) == ctx.before
      assert NetnsDaemon.overlap(ctx.daemon) == []
      assert {:ok, _} = started
      assert %{status: :rolled_back} = release
    end
  end

  describe "starting a child" do
    setup :up_stack

    test "replaces only that child, inside the running donor", ctx do
      [sonarr, _radarr] = ctx.children
      [old_sonarr, radarr_id] = ctx.before.children
      {:ok, sonarr} = Deployments.update_status(sonarr, :failed, error: "exited")

      assert {:ok, release} = Deployments.start_deployment(sonarr)
      assert release.deployment_id == sonarr.id
      assert release.plan["kind"] == "start"
      assert run_release(release).status == :running

      stack = assert_stack_serving(ctx.daemon, ctx.donor, ctx.children)
      assert stack.donor == ctx.before.donor
      assert [new_sonarr, ^radarr_id] = stack.children
      assert new_sonarr != old_sonarr
    end
  end

  describe "a container whose first start fails" do
    defp spec(overrides \\ %{}) do
      Map.merge(
        %{
          service_name: "myapp",
          image: "nginx:latest",
          network: "myapp_net",
          env: %{},
          labels: %{"homelab.managed" => "true", "homelab.deployment_id" => "42"},
          memory_limit: 0,
          cpu_limit: 0,
          volumes: [],
          ports: []
        },
        overrides
      )
    end

    test "is removed, and the deploy fails with the start's error", %{daemon: daemon} do
      start_error = {:error, {:http_error, 500, %{"message" => "port is already allocated"}}}
      NetnsDaemon.plan(daemon, "42", %{start: start_error})

      assert DockerEngine.deploy(spec()) == start_error
      assert NetnsDaemon.containers(daemon) == []
    end

    test "that cannot be removed fails with both errors and stays stopped", %{daemon: daemon} do
      start_reason = {:http_error, 500, %{"message" => "port is already allocated"}}
      remove_reason = {:http_error, 500, %{"message" => "removal already in progress"}}
      NetnsDaemon.plan(daemon, "42", %{start: {:error, start_reason}})
      # The daemon numbers containers from c1; this is the first one it creates.
      NetnsDaemon.fail_remove(daemon, "c1", {:error, remove_reason})

      assert DockerEngine.deploy(spec()) ==
               {:error,
                {:unproven_not_removed, {:new_container_not_removed, "c1", remove_reason},
                 start_reason}}

      assert [%{id: "c1", state: "created"}] = NetnsDaemon.containers(daemon)
    end
  end

  describe "a finished stack swap that could not remove a previous container" do
    setup :up_stack

    test "reports the container it left on the step and in the activity feed", ctx do
      error = {:error, {:http_error, 500, %{"message" => "removal already in progress"}}}
      NetnsDaemon.fail_remove(ctx.daemon, ctx.before.donor, error)

      release = run_stack(ctx.donor)

      assert release.status == :running
      remove = Enum.find(release.steps, &(&1.type == :remove_previous_stack))
      assert remove.status == :failed
      assert remove.reason_message =~ ctx.before.donor

      assert Enum.any?(
               ActivityLog.all(),
               &(&1.level == :warn and &1.message =~ "remove_previous_stack" and
                   &1.message =~ ctx.before.donor)
             )
    end

    test "has it removed by the next stack release, which then replaces the stack", ctx do
      error = {:error, {:http_error, 500, %{"message" => "removal already in progress"}}}
      NetnsDaemon.fail_remove(ctx.daemon, ctx.before.donor, error)
      assert run_stack(ctx.donor).status == :running
      NetnsDaemon.allow_remove(ctx.daemon, ctx.before.donor)

      release = run_stack(ctx.donor)

      assert {release.status, release.error_message} == {:running, nil}
      assert_stack_serving(ctx.daemon, ctx.donor, ctx.children)
      refute Enum.any?(NetnsDaemon.containers(ctx.daemon), &(&1.id == ctx.before.donor))
    end

    test "that still cannot be removed fails the next stack release before it stops anything",
         ctx do
      error = {:error, {:http_error, 500, %{"message" => "removal already in progress"}}}
      NetnsDaemon.fail_remove(ctx.daemon, ctx.before.donor, error)
      assert run_stack(ctx.donor).status == :running
      swapped = snapshot(ctx.daemon, ctx.donor, ctx.children)
      log_before = NetnsDaemon.log(ctx.daemon)

      release = run_stack(ctx.donor)

      assert release.status == :rolled_back
      assert release.error_message =~ ctx.before.donor
      assert release.error_message =~ "removal already in progress"
      assert NetnsDaemon.log(ctx.daemon) == log_before
      assert snapshot(ctx.daemon, ctx.donor, ctx.children) == swapped

      for id <- [swapped.donor | swapped.children],
          do: assert(NetnsDaemon.connected?(ctx.daemon, id))
    end

    test "is removed, never put back, when that member is deployed on its own", ctx do
      [sonarr, _radarr] = ctx.children
      [old_sonarr, _] = ctx.before.children
      error = {:error, {:http_error, 500, %{"message" => "removal already in progress"}}}
      NetnsDaemon.fail_remove(ctx.daemon, old_sonarr, error)
      assert run_stack(ctx.donor).status == :running
      swapped = snapshot(ctx.daemon, ctx.donor, ctx.children)
      [new_sonarr, _] = swapped.children
      NetnsDaemon.allow_remove(ctx.daemon, old_sonarr)
      already_logged = length(NetnsDaemon.log(ctx.daemon))

      # The member's own replacement then fails, so the deploy brings back whatever it
      # took to be the previous container.
      NetnsDaemon.plan(ctx.daemon, sonarr.id, %{
        start: {:error, {:http_error, 500, %{"message" => "port is already allocated"}}}
      })

      {:ok, sonarr} = Deployments.update_status(sonarr, :failed, error: "exited")
      assert {:ok, release} = Deployments.start_deployment(sonarr)
      assert run_release(release).status == :rolled_back

      # The container the finished swap proved is the one serving again, and the
      # leftover from before the swap is gone without ever having been started.
      refute Enum.any?(NetnsDaemon.containers(ctx.daemon), &(&1.id == old_sonarr))
      refute {:start, old_sonarr} in Enum.drop(NetnsDaemon.log(ctx.daemon), already_logged)
      assert NetnsDaemon.connected?(ctx.daemon, new_sonarr)

      refute Enum.find(NetnsDaemon.containers(ctx.daemon), &(&1.id == new_sonarr)).name =~
               ~r/-previous$/

      assert Deployments.get_deployment!(sonarr.id).external_id == new_sonarr
      assert NetnsDaemon.overlap(ctx.daemon) == []
    end
  end
end
