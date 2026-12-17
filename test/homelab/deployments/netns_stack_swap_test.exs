defmodule Homelab.Deployments.NetnsStackSwapTest do
  @moduledoc """
  A network-namespace stack is replaced as one unit: a release that fails anywhere leaves
  the previous donor and every previous child running, with the children inside the
  donor's namespace, and two donors never run at once.

  Real releases drive the real `DockerEngine` against `Homelab.Test.NetnsDaemon`, which
  models what a real daemon does to a child when its donor stops: the child keeps
  running with no network until it is started again.
  """
  use Homelab.DataCase, async: false

  # Several releases here fail on purpose; the runner logs the rollback.
  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Netns, ReleaseRunner, Releases}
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

    # The stack as it runs before each test's release: brought up from nothing.
    assert run_stack(donor).status == :running
    stack = snapshot(daemon, donor, children)
    assert Enum.all?([stack.donor | stack.children], &NetnsDaemon.connected?(daemon, &1))

    %{
      daemon: daemon,
      tenant: tenant,
      donor: donor,
      children: children,
      before: stack,
      containers_before: containers(daemon)
    }
  end

  # What a container is called and how the daemon restarts it.
  defp containers(daemon) do
    daemon
    |> NetnsDaemon.containers()
    |> Enum.map(&Map.take(&1, [:id, :name, :restart_policy]))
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

  defp run_stack(donor) do
    {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(donor.id))
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  # The container id each row names, checked against the daemon: the row's container is
  # there under the deployment's name.
  defp snapshot(daemon, donor, children) do
    ids =
      for d <- [donor | children] do
        row = Deployments.get_deployment!(d.id)
        assert %{id: id} = Enum.find(NetnsDaemon.containers(daemon), &(&1.id == row.external_id))
        id
      end

    %{donor: hd(ids), children: tl(ids)}
  end

  # What a failed release must leave: the same containers as before, each named by its
  # row, under its own name and restart policy, every child inside the running donor's
  # namespace, nothing else on the host, and no moment at which two containers of one
  # deployment ran together.
  #
  # `left_over` names containers the caller has already accounted for.
  defp assert_previous_stack_serving(ctx, left_over \\ []) do
    %{daemon: daemon, donor: donor, children: children, before: before} = ctx

    assert snapshot(daemon, donor, children) == before

    for id <- [before.donor | before.children] do
      assert NetnsDaemon.connected?(daemon, id),
             "#{id} is not in a live namespace: #{inspect(NetnsDaemon.containers(daemon))}"
    end

    assert Enum.reject(containers(daemon), &(&1.id in left_over)) == ctx.containers_before

    for child <- children do
      row = Deployments.get_deployment!(child.id)
      assert row.netns_parent_external_id == before.donor
      refute row.status == :failed, "#{child.id}: #{row.error_message}"
    end

    refute Deployments.get_deployment!(donor.id).status == :failed
    assert Netns.stale_children() == []
    assert NetnsDaemon.overlap(daemon) == []
  end

  describe "a stack release that fails" do
    test "on the donor's replacement brings every child back into the donor's namespace", ctx do
      NetnsDaemon.plan(ctx.daemon, ctx.donor.id, %{health: ["starting", "unhealthy"]})

      release = run_stack(ctx.donor)

      assert release.status == :rolled_back
      assert release.error_message =~ "unhealthy"
      assert_previous_stack_serving(ctx)
    end

    test "on a child after the donor was replaced gives the whole previous stack back", ctx do
      [_sonarr, radarr] = ctx.children

      NetnsDaemon.plan(ctx.daemon, radarr.id, %{
        start: {:error, {:http_error, 500, %{"message" => "port is already allocated"}}}
      })

      release = run_stack(ctx.donor)

      assert release.status == :rolled_back
      assert release.error_message =~ "port is already allocated"
      assert_previous_stack_serving(ctx)
    end

    test "on the first child's create gives the whole previous stack back", ctx do
      [sonarr, _radarr] = ctx.children

      NetnsDaemon.plan(ctx.daemon, sonarr.id, %{
        create: {:error, {:http_error, 500, %{"message" => "no space left on device"}}}
      })

      release = run_stack(ctx.donor)

      assert release.status == :rolled_back
      assert release.error_message =~ "no space left on device"
      assert_previous_stack_serving(ctx)
    end

    test "because a child's spec cannot be built stops nothing", ctx do
      [_sonarr, radarr] = ctx.children
      radarr = Deployments.get_deployment!(radarr.id)

      radarr.app_template
      |> Ecto.Changeset.change(required_env: ["API_KEY"])
      |> Repo.update!()

      log_before = NetnsDaemon.log(ctx.daemon)
      release = run_stack(ctx.donor)

      assert release.status == :rolled_back
      assert release.error_message =~ "missing_required_env"
      assert release.error_message =~ "API_KEY"

      # Nothing on the host was stopped, started or removed.
      assert NetnsDaemon.log(ctx.daemon) == log_before
      assert_previous_stack_serving(ctx)
    end

    test "leaves a child that was stopped before it stopped", ctx do
      [sonarr_id, radarr_id] = ctx.before.children
      {:ok, _} = NetnsDaemon.stop_container(ctx.daemon, radarr_id)
      NetnsDaemon.plan(ctx.daemon, ctx.donor.id, %{health: ["starting", "unhealthy"]})

      release = run_stack(ctx.donor)

      assert release.status == :rolled_back
      assert snapshot(ctx.daemon, ctx.donor, ctx.children) == ctx.before
      assert containers(ctx.daemon) == ctx.containers_before
      assert NetnsDaemon.connected?(ctx.daemon, ctx.before.donor)
      assert NetnsDaemon.connected?(ctx.daemon, sonarr_id)

      assert %{state: "exited"} =
               Enum.find(NetnsDaemon.containers(ctx.daemon), &(&1.id == radarr_id))

      assert NetnsDaemon.overlap(ctx.daemon) == []
    end
  end

  describe "a stack release replaced by a newer one while its stack is set aside" do
    test "gives the previous stack back before the newer release replaces it", ctx do
      [sonarr, _radarr] = ctx.children
      test_pid = self()

      # Inside the stack release, once the donor's replacement is up and the first
      # child's is about to be created, the operator saves again.
      NetnsDaemon.on_create(ctx.daemon, sonarr.id, fn ->
        {:ok, successor} =
          Deployments.redeploy_netns_stack(Deployments.get_deployment!(ctx.donor.id))

        send(test_pid, {:successor, successor.id})
      end)

      release = run_stack(ctx.donor)
      assert_received {:successor, successor_id}

      assert release.status == :superseded
      assert_previous_stack_serving(ctx)

      ReleaseRunner.run(successor_id, owner: "t")
      assert Releases.get_release(successor_id).status == :running

      after_release = snapshot(ctx.daemon, ctx.donor, ctx.children)
      assert after_release.donor != ctx.before.donor

      for id <- [after_release.donor | after_release.children],
          do: assert(NetnsDaemon.connected?(ctx.daemon, id))

      assert Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id) |> Enum.sort() ==
               Enum.sort([after_release.donor | after_release.children])

      assert NetnsDaemon.overlap(ctx.daemon) == []
    end
  end

  describe "a stack release that cannot remove a previous container" do
    test "keeps the new stack and names the container it left behind", ctx do
      error = {:error, {:http_error, 500, %{"message" => "removal already in progress"}}}
      NetnsDaemon.fail_remove(ctx.daemon, ctx.before.donor, error)

      release = run_stack(ctx.donor)

      assert release.status == :running
      remove = Enum.find(release.steps, &(&1.type == :remove_previous_stack))
      assert remove.status == :failed
      assert remove.reason_message =~ ctx.before.donor
      assert remove.reason_message =~ "removal already in progress"

      after_release = snapshot(ctx.daemon, ctx.donor, ctx.children)

      for id <- [after_release.donor | after_release.children],
          do: assert(NetnsDaemon.connected?(ctx.daemon, id))

      # Only the donor's previous container is left, stopped, under its set-aside name
      # and with no restart policy, so nothing starts it beside the new donor.
      left = Enum.find(NetnsDaemon.containers(ctx.daemon), &(&1.id == ctx.before.donor))
      assert left.name =~ ~r/-previous$/
      assert left.restart_policy == %{"Name" => "no"}
      refute NetnsDaemon.connected?(ctx.daemon, ctx.before.donor)

      assert Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id) |> Enum.sort() ==
               Enum.sort([ctx.before.donor, after_release.donor | after_release.children])

      assert NetnsDaemon.overlap(ctx.daemon) == []
    end
  end

  describe "a stack release that succeeds" do
    test "replaces every member, with every child in the new donor's namespace", ctx do
      release = run_stack(ctx.donor)
      assert release.status == :running

      after_release = snapshot(ctx.daemon, ctx.donor, ctx.children)
      assert after_release.donor != ctx.before.donor

      for {old, new} <- Enum.zip(ctx.before.children, after_release.children),
          do: assert(old != new)

      for id <- [after_release.donor | after_release.children],
          do: assert(NetnsDaemon.connected?(ctx.daemon, id))

      # The previous containers are gone once the new stack is up.
      assert Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id) |> Enum.sort() ==
               Enum.sort([after_release.donor | after_release.children])

      for child <- ctx.children,
          do:
            assert(
              Deployments.get_deployment!(child.id).netns_parent_external_id ==
                after_release.donor
            )

      assert NetnsDaemon.overlap(ctx.daemon) == []
    end
  end

  describe "adding a child to a running stack" do
    test "keeps every running sibling in the donor's namespace", ctx do
      lidarr = template("lidarr", image: "lidarr:1")

      assert {:ok, %{deployment: new_child, release: release}} =
               Deployments.create_and_deploy_release(%{
                 tenant_id: ctx.tenant.id,
                 app_template_id: lidarr.id,
                 network_parent_id: ctx.donor.id,
                 env_overrides: %{}
               })

      ReleaseRunner.run(release.id, owner: "t")
      assert Releases.get_release(release.id).status == :running

      stack = snapshot(ctx.daemon, ctx.donor, ctx.children ++ [new_child])

      for id <- [stack.donor | stack.children] do
        assert NetnsDaemon.connected?(ctx.daemon, id),
               "#{id} is not in a live namespace: #{inspect(NetnsDaemon.containers(ctx.daemon))}"
      end

      for child <- ctx.children ++ [new_child],
          do:
            assert(Deployments.get_deployment!(child.id).netns_parent_external_id == stack.donor)

      assert Netns.stale_children() == []
      assert NetnsDaemon.overlap(ctx.daemon) == []
    end

    test "that fails to start gives the previous stack back without it", ctx do
      lidarr = template("lidarr", image: "lidarr:1")

      assert {:ok, %{deployment: new_child, release: release}} =
               Deployments.create_and_deploy_release(%{
                 tenant_id: ctx.tenant.id,
                 app_template_id: lidarr.id,
                 network_parent_id: ctx.donor.id,
                 env_overrides: %{}
               })

      NetnsDaemon.plan(ctx.daemon, new_child.id, %{
        start: {:error, {:http_error, 500, %{"message" => "port is already allocated"}}}
      })

      ReleaseRunner.run(release.id, owner: "t")

      assert Releases.get_release(release.id).status == :rolled_back
      assert Deployments.get_deployment!(new_child.id).external_id == nil

      # `DockerEngine.deploy/1` leaves a created container whose first start failed, for
      # any deployment; it never ran.
      assert [%{id: never_started, state: "created"}] =
               Enum.filter(
                 NetnsDaemon.containers(ctx.daemon),
                 &(&1.deployment_id == to_string(new_child.id))
               )

      assert_previous_stack_serving(ctx, [never_started])
    end

    test "with companions beside the donor is refused", ctx do
      lidarr = template("lidarr", image: "lidarr:1")
      db = insert(:deployment, tenant: ctx.tenant, app_template: template("db", image: "db:1"))

      child =
        insert(:deployment,
          tenant: ctx.tenant,
          app_template: lidarr,
          network_parent_id: ctx.donor.id,
          status: :pending
        )

      assert {:error, {:companions_beside_running_netns_donor, [db_id]}} =
               Deployments.deploy_release(child, [db])

      assert db_id == db.id
    end
  end
end
