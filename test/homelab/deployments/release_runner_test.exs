defmodule Homelab.Deployments.ReleaseRunnerTest do
  # async: false — the handler registry is injected via Application env, which is
  # process-global, so these must not run concurrently with other config writers.
  use Homelab.DataCase, async: false

  import Homelab.Factory

  # Most of this file drives deliberate failures — rollbacks, interrupted rollbacks, a
  # queue with its jobs table renamed out from under it — and each one logs at :warning
  # or :error on the way to the state being asserted. The assertions are the record.
  @moduletag :capture_log

  alias Homelab.Backups.Hold
  alias Homelab.Deployments.{Releases, ReleaseRunner}

  # A controllable handler that reports each run/compensate to the test process
  # and can be told to fail at a given step position. Idempotency probe included
  # for the resume test.
  defmodule TestHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def run(step, ctx) do
      cfg = Application.get_env(:homelab, :test_release_handler)
      send(cfg.pid, {:run, step.position, step.type})

      # Stands in for a second config save landing while this step is in flight — the
      # one moment a runner cannot be stopped, and so the only interesting one.
      if step.position == cfg[:supersede_at] do
        Homelab.Deployments.Releases.supersede_release(ctx.release)
      end

      if step.position == cfg[:fail_at] do
        {:error, {:boom, step.position}}
      else
        {:ok, %{"ran" => step.position}}
      end
    end

    @impl true
    def compensate(step, _ctx) do
      cfg = Application.get_env(:homelab, :test_release_handler)
      send(cfg.pid, {:compensate, step.position, step.type})
      :ok
    end
  end

  # A handler that always declines. Reports the same way `TestHandler` does, so a test
  # can prove it neither ran nor was compensated.
  defmodule SkippingHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def skip?(_step, _ctx), do: {:skip, "nothing for this deployment to do"}

    @impl true
    def run(step, _ctx) do
      send(pid(), {:run, step.position, step.type})
      {:ok, %{}}
    end

    @impl true
    def compensate(step, _ctx) do
      send(pid(), {:compensate, step.position, step.type})
      :ok
    end

    defp pid, do: Application.get_env(:homelab, :test_release_handler).pid
  end

  setup context do
    # Route every step type through the controllable handler. RESTORE (not delete)
    # the original registry on exit, or other tests (e.g. the greenfield release
    # e2e) lose the real handlers and silently run NoopHandler.
    original_handlers = Application.fetch_env(:homelab, :release_step_handlers)
    Application.put_env(:homelab, :release_step_handlers, %{default: TestHandler})

    Application.put_env(:homelab, :test_release_handler, %{
      pid: self(),
      fail_at: context[:fail_at],
      supersede_at: context[:supersede_at]
    })

    on_exit(fn ->
      case original_handlers do
        {:ok, value} -> Application.put_env(:homelab, :release_step_handlers, value)
        :error -> Application.delete_env(:homelab, :release_step_handlers)
      end

      Application.delete_env(:homelab, :test_release_handler)
    end)

    :ok
  end

  defp plan(
         deployment,
         types \\ [:network, :provision_credentials, :app_container, :publish_ingress]
       ) do
    {:ok, release} = Releases.plan_release(deployment, Enum.map(types, &%{type: &1}))
    release
  end

  describe "while a backup has the app" do
    test "the release waits, and runs once the app is back" do
      deployment = insert(:deployment)
      {:ok, hold} = Hold.acquire(deployment, :backup)
      release = plan(deployment)

      assert {:snooze, _seconds} = ReleaseRunner.run(release.id, owner: "t1")
      refute_received {:run, _position, _type}

      {:ok, []} = Hold.release(hold)
      assert :ok = ReleaseRunner.run(release.id, owner: "t1")
      assert_received {:run, 1, :network}
    end

    test "so does a release of another app that deploys this one as one of its steps" do
      child = insert(:deployment)
      {:ok, _hold} = Hold.acquire(child, :backup)

      {:ok, release} =
        Releases.plan_release(insert(:deployment), [
          %{type: :app_container, resource_handle: %{"deployment_id" => to_string(child.id)}}
        ])

      assert {:snooze, _seconds} = ReleaseRunner.run(release.id, owner: "t1")
      refute_received {:run, _position, _type}
    end
  end

  describe "happy path" do
    test "runs every step in order and lands the release in :running" do
      release = plan(insert(:deployment))

      assert :ok = ReleaseRunner.run(release.id, owner: "t1")

      # Steps ran in ascending position.
      assert_received {:run, 1, :network}
      assert_received {:run, 2, :provision_credentials}
      assert_received {:run, 3, :app_container}
      assert_received {:run, 4, :publish_ingress}

      release = Releases.get_release(release.id)
      assert release.status == :running
      assert Enum.all?(release.steps, &(&1.status == :completed))

      # Each completed step recorded its handle.
      handles = Map.new(release.steps, &{&1.position, &1.resource_handle["ran"]})
      assert handles == %{1 => 1, 2 => 2, 3 => 3, 4 => 4}
    end
  end

  defp skipping_registry do
    Application.put_env(:homelab, :release_step_handlers, %{
      default: TestHandler,
      publish_dns: SkippingHandler
    })
  end

  describe "skipped steps" do
    test "a handler that declines records the reason instead of running" do
      skipping_registry()
      release = plan(insert(:deployment), [:app_container, :publish_dns, :publish_ingress])

      assert :ok = ReleaseRunner.run(release.id, owner: "t1")

      refute_received {:run, 2, :publish_dns}

      release = Releases.get_release(release.id)
      assert release.status == :running

      skipped = Enum.find(release.steps, &(&1.type == :publish_dns))
      assert skipped.status == :skipped
      assert skipped.reason_type == "skipped"
      assert skipped.reason_message == "nothing for this deployment to do"
    end

    # `skip?/2` is optional, so a handler that performs work unconditionally implements
    # none. `TestHandler` is one.
    test "a handler that implements no skip?/2 runs every step" do
      release = plan(insert(:deployment), [:app_container, :publish_dns])

      refute function_exported?(TestHandler, :skip?, 2)
      assert :ok = ReleaseRunner.run(release.id, owner: "t1")

      assert_received {:run, 1, :app_container}
      assert_received {:run, 2, :publish_dns}

      release = Releases.get_release(release.id)
      assert Enum.all?(release.steps, &(&1.status == :completed))
    end

    # The reason the dispatch asks `Code.ensure_loaded?/1` first: a module that has not
    # been loaded yet exports nothing, and its condition would be read as "run".
    test "a handler not yet loaded is still asked whether to skip" do
      release = plan(insert(:deployment), [:app_container, :publish_dns])

      Application.put_env(:homelab, :release_step_handlers, %{
        default: TestHandler,
        publish_dns: Homelab.Support.AlwaysSkipsHandler
      })

      :code.purge(Homelab.Support.AlwaysSkipsHandler)
      :code.delete(Homelab.Support.AlwaysSkipsHandler)
      refute function_exported?(Homelab.Support.AlwaysSkipsHandler, :skip?, 2)

      assert :ok = ReleaseRunner.run(release.id, owner: "t1")

      skipped = Enum.find(Releases.get_release(release.id).steps, &(&1.type == :publish_dns))
      assert skipped.status == :skipped
      assert skipped.reason_message == "this handler never has anything to do"
    end

    # A skipped `publish_dns` that got compensated would delete a DNS record the
    # release never created.
    @tag fail_at: 3
    test "a rollback walks past a skipped step" do
      skipping_registry()
      release = plan(insert(:deployment), [:app_container, :publish_dns, :publish_ingress])

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t1")

      assert_received {:compensate, 1, :app_container}
      refute_received {:compensate, 2, :publish_dns}

      release = Releases.get_release(release.id)
      assert Enum.find(release.steps, &(&1.type == :publish_dns)).status == :skipped
    end
  end

  describe "advisory steps" do
    # `:verify_public_url` observes rather than performs, and everything it waits on is
    # outside the deploy — a DNS TTL at the provider, an ACME order, a resolver cache.
    # Rolling back would undeploy a container that came up correctly and hand the
    # operator an empty box over a certificate that arrived a minute later.
    test "a failed URL check is recorded but does not roll the release back" do
      deployment = insert(:deployment, domain: "app.example.test")

      {:ok, release} =
        Releases.plan_release(deployment, [
          %{type: :app_container},
          %{type: :publish_ingress},
          %{type: :verify_public_url}
        ])

      # The REAL handler for the step under test, the double for everything else — so the
      # advisory seam is exercised end to end while the other steps still report to this
      # process. Deleting the registry instead would fall through to `NoopHandler`, and
      # the step would pass for the wrong reason.
      Application.put_env(:homelab, :release_step_handlers, %{
        default: TestHandler,
        verify_public_url: Homelab.Deployments.ReleaseSteps.VerifyPublicUrl
      })

      Application.put_env(:homelab, :url_probe_result, :holding)

      on_exit(fn -> Application.delete_env(:homelab, :url_probe_result) end)

      assert :ok = ReleaseRunner.run(release.id, owner: "t1")

      release = Releases.get_release(release.id)

      # The deploy succeeded and the container is serving.
      assert release.status == :running

      # And the check that did not pass says so, in place, with a reason.
      verify = Enum.find(release.steps, &(&1.type == :verify_public_url))
      assert verify.status == :failed
      assert verify.reason_message =~ "url_unreachable"

      # Nothing was undone: the steps before it are still completed.
      assert Enum.find(release.steps, &(&1.type == :app_container)).status == :completed
      assert Enum.find(release.steps, &(&1.type == :publish_ingress)).status == :completed
    end

    # The rule is scoped to the advisory list, not loosened for everything.
    @tag fail_at: 2
    test "a non-advisory step failing still rolls the release back" do
      release = plan(insert(:deployment), [:app_container, :publish_ingress])

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t1")
      assert Releases.get_release(release.id).status == :rolled_back
    end
  end

  describe "supersession" do
    test "a release superseded before its job runs does nothing at all" do
      release = plan(insert(:deployment))
      assert {:ok, _} = Releases.supersede_release(release)

      assert :ok = ReleaseRunner.run(release.id, owner: "t1")

      refute_received {:run, _, _}
      refute_received {:compensate, _, _}
      assert Releases.get_release(release.id).status == :superseded
    end

    # The case the step boundary exists for. A handler cannot be interrupted, so the
    # runner finishes the step it is in and stops at the next boundary.
    @tag supersede_at: 2
    test "a runner superseded mid-flight stands down without compensating" do
      release = plan(insert(:deployment))

      assert :ok = ReleaseRunner.run(release.id, owner: "t1")

      # The step that superseded it still finished — it was already running.
      assert_received {:run, 1, _}
      assert_received {:run, 2, _}

      # Nothing after it started, and nothing before it was undone. Compensating would
      # undeploy the container the successor is about to re-create.
      refute_received {:run, 3, _}
      refute_received {:compensate, _, _}

      release = Releases.get_release(release.id)
      assert release.status == :superseded
      assert release.error_message == Releases.supersede_note()

      # The lease is handed back rather than left to expire, so the successor's job stops
      # snoozing immediately instead of waiting out the TTL.
      assert is_nil(release.lease_owner)
      assert is_nil(release.lease_expires_at)
    end

    # The handover gate. Status alone cannot answer this: the outgoing release is already
    # terminal while its runner is still inside a step.
    test "a successor snoozes while the release it replaced still holds a live lease" do
      deployment = insert(:deployment)
      outgoing = plan(deployment)

      # An outgoing runner mid-step: leased, and superseded underneath it.
      assert {:ok, _} = Releases.acquire_lease(outgoing, "outgoing-runner", 120)
      assert {:ok, _} = Releases.supersede_release(outgoing)

      successor = plan(deployment)

      assert {:snooze, _seconds} = ReleaseRunner.run(successor.id, owner: "t2")
      refute_received {:run, _, _}

      # Once that runner hands the lease back, the successor proceeds.
      assert :ok = Releases.clear_lease(outgoing.id, "outgoing-runner")
      assert :ok = ReleaseRunner.run(successor.id, owner: "t2")

      assert_received {:run, 1, _}
      assert Releases.get_release(successor.id).status == :running
    end
  end

  describe "failure and compensation" do
    @tag fail_at: 3
    test "rolls back completed steps in reverse order and stops" do
      release = plan(insert(:deployment))

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t1")

      # Steps 1..3 attempted; 4 never reached.
      assert_received {:run, 1, _}
      assert_received {:run, 2, _}
      assert_received {:run, 3, _}
      refute_received {:run, 4, _}

      # Compensation walks completed steps (1,2) in DESCENDING order. The failed
      # step (3) is not compensated.
      assert_received {:compensate, 2, _}
      assert_received {:compensate, 1, _}
      refute_received {:compensate, 3, _}

      release = Releases.get_release(release.id)
      assert release.status == :rolled_back

      by_pos = Map.new(release.steps, &{&1.position, &1.status})
      assert by_pos[1] == :compensated
      assert by_pos[2] == :compensated
      assert by_pos[3] == :failed
      assert by_pos[4] == :pending
    end

    @tag fail_at: 2
    test "notifies admins with a deployment link on rollback" do
      admin = insert(:user, role: :admin)
      release = plan(insert(:deployment))

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t1")

      notifications = Homelab.Notifications.list_recent(admin.id, 10)
      assert Enum.any?(notifications, &(&1.title == "Release rolled back"))
      assert Enum.any?(notifications, &(&1.link == "/deployments/#{release.deployment_id}"))
    end
  end

  describe "crash resume" do
    test "reclaims a stuck :running step and does not re-run completed steps" do
      release = plan(insert(:deployment))
      [s1, s2, s3, _s4] = Enum.sort_by(release.steps, & &1.position)

      # Simulate a crash mid-release: 1,2 completed; 3 left :running.
      {:ok, _} = Releases.transition_step(s1, :completed, [:pending])
      {:ok, _} = Releases.transition_step(s2, :completed, [:pending])
      {:ok, _} = Releases.transition_step(s3, :running, [:pending])

      assert :ok = ReleaseRunner.run(release.id, owner: "t2")

      # Already-completed steps must NOT re-run.
      refute_received {:run, 1, _}
      refute_received {:run, 2, _}
      # The reclaimed step and the remaining one DO run.
      assert_received {:run, 3, _}
      assert_received {:run, 4, _}

      release = Releases.get_release(release.id)
      assert release.status == :running
      assert Enum.all?(release.steps, &(&1.status == :completed))
    end

    # `:rolling_back` is ACTIVE, not terminal, so the reconciler re-enqueues it and
    # `run/1`'s terminal guard lets it through — and `drive/2` sent it to `loop/2`, which
    # only asks for the next `:pending` step. A release interrupted mid-compensation was
    # therefore driven FORWARD: it wrote the Domain row, published A records to the
    # external DNS provider and attached ingress, all while rolling back.
    #
    # And it could never finish: `finalize/1`'s CAS excludes `:rolling_back`, so the
    # release sat active forever and `releases_one_active_per_deployment` blocked that
    # deployment from ever getting another release.
    test "a release interrupted mid-rollback compensates instead of running on" do
      deployment = insert(:deployment)
      release = plan(deployment)
      [s1, s2, _s3, _s4] = Enum.sort_by(release.steps, & &1.position)

      # Mid-compensation when the node died: 1 completed, 2 mid-compensate, 3 and 4
      # never reached.
      {:ok, _} = Releases.transition_step(s1, :completed, [:pending])
      {:ok, _} = Releases.transition_step(s2, :completed, [:pending])
      {:ok, _} = Releases.transition_step(s2, :compensating, [:completed])
      {:ok, _} = Releases.transition_release(release, :provisioning, [:planning])

      {:ok, release} =
        Releases.transition_release(Releases.get_release(release.id), :rolling_back, [
          :provisioning
        ])

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t-rb")

      # Nothing was driven forward. `:publish_ingress` here stands in for the real
      # blast radius: on the routed plan this position is a DNS record published to an
      # external, resolver-cached provider.
      refute_received {:run, 3, _}
      refute_received {:run, 4, _}

      # The interrupted step is re-compensated — `compensate/2` is contractually
      # idempotent — and the walk continues down.
      assert_received {:compensate, 2, _}
      assert_received {:compensate, 1, _}

      release = Releases.get_release(release.id)
      assert release.status == :rolled_back
    end

    # The other half: a rollback that finds nothing to compensate must still settle. It
    # used to run every remaining step, no-op `finalize/1`'s CAS, and return `:ok` with
    # the release still `:rolling_back` — permanently active, permanently blocking the
    # deployment's next release.
    test "a rollback with nothing to compensate still reaches a terminal status" do
      deployment = insert(:deployment)
      release = plan(deployment)

      {:ok, _} = Releases.transition_release(release, :provisioning, [:planning])

      {:ok, release} =
        Releases.transition_release(Releases.get_release(release.id), :rolling_back, [
          :provisioning
        ])

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t-rb2")

      refute_received {:run, _, _}
      assert Releases.get_release(release.id).status == :rolled_back

      # Terminal for real: the deployment can be given another release.
      refute Releases.get_active_release(deployment.id)
    end
  end

  # Delivers `{:beat, pid}` for every update of `releases` made by a process `runner`
  # started with its caller chain, which is the lease heartbeat: the runner's other
  # children are the step it runs, which writes no release in these tests, and Ecto's
  # parallel preloads, which only read. Repo telemetry runs in the process that made the
  # query. Delivered to the test unless `deliver` says otherwise.
  defp watch_beats(runner, deliver \\ nil) do
    test = self()
    deliver = deliver || fn message -> send(test, message) end
    id = "release-runner-test-beats-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:homelab, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if metadata.source == "releases" and
             match?({:ok, %{command: :update}}, metadata.result) and
             match?([^runner | _], Process.get(:"$callers")),
           do: deliver.({:beat, self()})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # Returns once a beat has pushed the lease's expiry past `taken_until`. A beat writes
  # `utc_now() + ttl` truncated to the second, so the expiry only moves past
  # `taken_until` once the wall clock has reached it: the lease has outlived the TTL it
  # was taken with.
  defp await_lease_renewed_past(release_id, taken_until) do
    assert_receive {:beat, _beat}, 2_000
    expires = Releases.get_release(release_id).lease_expires_at

    if DateTime.compare(expires, taken_until) == :gt,
      do: expires,
      else: await_lease_renewed_past(release_id, taken_until)
  end

  # The live processes whose caller chain starts at `parent`: the ones it started with
  # `Task` or with its caller chain carried over, as the heartbeat is.
  defp started_by(parent) do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        match?({_, [^parent | _]}, List.keyfind(dictionary, :"$callers", 0)),
        do: pid
  end

  # THE GitLab adoption bug. The lease was refreshed only BETWEEN steps, so a step
  # that outran the TTL (a backup copying tens of GB) let it lapse mid-flight. The
  # reconciler re-enqueues every release whose lease has expired, the second runner
  # reclaimed the still-`:running` step and re-ran it concurrently, and its
  # `File.rm_rf!` of the deterministic backup dest deleted the tree the first runner
  # was still checksumming — surfacing as "could not stream .../data/...: no such
  # file or directory" and rolling the whole adoption back.
  describe "lease heartbeat (a step longer than the TTL)" do
    defmodule BlockingHandler do
      @behaviour Homelab.Deployments.ReleaseStep.Handler

      @impl true
      def run(_step, _ctx) do
        cfg = Application.get_env(:homelab, :test_release_handler)
        send(cfg.pid, {:blocking_started, self()})

        receive do
          :proceed -> {:ok, %{"ran" => true}}
        after
          5_000 -> {:error, :test_timeout}
        end
      end

      @impl true
      def compensate(_step, _ctx), do: :ok
    end

    setup do
      Application.put_env(:homelab, :release_step_handlers, %{default: BlockingHandler})
      # A 1s lease renewed every 100ms: the step below stays blocked well past the
      # point the old code would have dropped it.
      Application.put_env(:homelab, :release_lease_ttl_seconds, 1)
      Application.put_env(:homelab, :release_lease_heartbeat_ms, 100)

      on_exit(fn ->
        Application.delete_env(:homelab, :release_lease_ttl_seconds)
        Application.delete_env(:homelab, :release_lease_heartbeat_ms)
      end)

      :ok
    end

    test "the release never becomes resumable while its step is still running" do
      release = plan(insert(:deployment), [:backup_verify])
      task = Task.async(fn -> ReleaseRunner.run(release.id, owner: "hb-owner") end)
      watch_beats(task.pid)

      assert_receive {:blocking_started, handler}, 1_000
      taken_until = Releases.get_release(release.id).lease_expires_at

      # Stay blocked until a beat has carried the lease past the 1s TTL it was taken
      # with. Without the heartbeat the lease lapses and the reconciler's resumable
      # query picks the release up — which is what let a second runner start on top of
      # the first.
      await_lease_renewed_past(release.id, taken_until)

      resumable =
        taken_until
        |> DateTime.add(1, :second)
        |> Releases.list_resumable_releases()
        |> Enum.map(& &1.id)

      refute release.id in resumable, "a running step must keep its lease alive"

      send(handler, :proceed)
      assert :ok = Task.await(task, 5_000)
      assert Releases.get_release(release.id).status == :running
    end

    # Someone else takes ownership out from under the running step. The heartbeat must
    # NOT resurrect it: two runners both believing they own the release is the exact
    # state the lease exists to prevent. What the runner does about it instead is in
    # `release_lease_heartbeat_test.exs`.
    test "a lease another owner holds is not renewed" do
      release = plan(insert(:deployment), [:backup_verify])
      {:ok, _} = Releases.acquire_lease(release, "hb-owner", 1)

      {1, _} =
        Homelab.Deployments.Release
        |> where([r], r.id == ^release.id)
        |> Homelab.Repo.update_all(set: [lease_owner: "thief"])

      assert Releases.renew_lease(release.id, "hb-owner", 1) == :lost
      assert Releases.get_release(release.id).lease_owner == "thief"
    end

    # The beat is what holds the lease open past its TTL, so a beat that outlives the
    # step it was protecting holds the release open forever — nothing else ever writes
    # `lease_expires_at` back down, and the reconciler's resumable query is keyed on it.
    # So once the run has returned, nothing the runner started may still be running:
    # the beat it ran the step under, or any other.
    test "the heartbeat stops when the step it protects does" do
      release = plan(insert(:deployment), [:backup_verify])
      task = Task.async(fn -> ReleaseRunner.run(release.id, owner: "hb-owner") end)
      watch_beats(task.pid)

      assert_receive {:blocking_started, handler}, 1_000
      assert_receive {:beat, _beat}, 2_000

      send(handler, :proceed)
      assert :ok = Task.await(task, 5_000)

      runner = task.pid
      runner_ref = Process.monitor(runner)
      assert_receive {:DOWN, ^runner_ref, :process, ^runner, _reason}

      assert started_by(runner) == [],
             "a process the runner started is still running after the run returned"
    end
  end

  describe "lease heartbeat (a compensation walk longer than the TTL)" do
    # The forward path renews the lease while a handler runs. Compensation did not: the
    # lease was acquired once at the top of `rollback/3` and the whole descending walk
    # ran under it. A rollback undeploying several containers — each a stop with the
    # daemon's timeout, a force-rm and a network prune — outlives the TTL, and
    # `list_resumable_releases/0` then hands the release to a SECOND runner while the
    # first is still compensating.
    defmodule SlowCompensator do
      @behaviour Homelab.Deployments.ReleaseStep.Handler

      @impl true
      def run(step, _ctx) do
        cfg = Application.get_env(:homelab, :test_release_handler)

        if step.position == cfg[:fail_at],
          do: {:error, {:boom, step.position}},
          else: {:ok, %{"ran" => step.position}}
      end

      @impl true
      def compensate(step, _ctx) do
        cfg = Application.get_env(:homelab, :test_release_handler)

        # The FIRST step compensated (the walk is descending) sits past the TTL. The
        # next one then reports whether a rival runner could have taken the release
        # out from under it — which is the actual damage, not the elapsed time.
        if step.position == cfg[:slow_at] do
          cfg.outlast_lease.()
        else
          send(
            cfg.pid,
            {:rival, step.position, Releases.acquire_lease(cfg.release, "rival-runner", 120)}
          )
        end

        :ok
      end
    end

    setup do
      Application.put_env(:homelab, :release_step_handlers, %{default: SlowCompensator})
      Application.put_env(:homelab, :release_lease_ttl_seconds, 1)
      Application.put_env(:homelab, :release_lease_heartbeat_ms, 100)

      on_exit(fn ->
        Application.delete_env(:homelab, :release_lease_ttl_seconds)
        Application.delete_env(:homelab, :release_lease_heartbeat_ms)
      end)

      :ok
    end

    test "the lease is held for the whole walk, not just its first step" do
      release = plan(insert(:deployment), [:network, :app_container, :publish_ingress])

      # The runner is this process, called directly below, and the walk runs in a process
      # of its own, so the beats go to the walk once it has said where it is.
      watch_beats(self(), fn message ->
        if walk = Process.whereis(:release_runner_test_walk), do: send(walk, message)
      end)

      outlast_lease = fn ->
        Process.register(self(), :release_runner_test_walk)
        taken_until = Releases.get_release(release.id).lease_expires_at
        await_lease_renewed_past(release.id, taken_until)
      end

      Application.put_env(:homelab, :test_release_handler, %{
        pid: self(),
        fail_at: 3,
        slow_at: 2,
        release: release,
        outlast_lease: outlast_lease
      })

      assert {:cancel, _} = ReleaseRunner.run(release.id, owner: "rb-owner")

      # Step 2 compensated until a beat had carried the lease past its 1s TTL; step 1
      # then asked whether anyone else could have grabbed the release mid-walk. Without
      # a heartbeat no beat comes, step 2's compensation fails, and the walk stops
      # before step 1 asks.
      assert_received {:rival, 1, result}

      assert result == :taken,
             "a second runner acquired the lease mid-compensation: #{inspect(result)}"
    end
  end

  describe "lease contention" do
    test "snoozes when another owner holds an unexpired lease" do
      release = plan(insert(:deployment))
      {:ok, _} = Releases.acquire_lease(release, "other-owner", 120)

      assert {:snooze, secs} = ReleaseRunner.run(release.id, owner: "t3")
      assert is_integer(secs) and secs > 0

      # No work happened.
      refute_received {:run, _, _}
      assert Releases.get_release(release.id).status == :planning
    end
  end

  describe "enqueue_or_log/1" do
    # The one case this function exists for is the one it did not handle.
    #
    # Its docstring names "the job queue was briefly unreachable", and it matched only
    # `{:error, reason}`. `Oban.insert/1` returns that shape for a CHANGESET failure; a
    # BACKEND failure raises out of `Engine.insert_job` -> `Repo.transaction`. So the
    # raise propagated to a caller holding an already-committed `:planning` release —
    # `deploy_release/2`, `create_and_deploy_release/2`, `redeploy_netns_stack/1` and
    # `Adoption.apply_service/3` — and each reported a failed deploy for a release that
    # is in fact fine and that the reconciler will resume.
    #
    # Broken at the backend rather than by stubbing `enqueue/1`: the point is that
    # `Oban.insert/1` RAISES, and a test that asserted anything else would pass over a
    # function that still only matched `{:error, _}`. The DDL runs inside the sandbox
    # transaction, so it is undone with everything else.
    test "survives a backend failure, which raises rather than returning an error" do
      release = plan(insert(:deployment))

      Homelab.ObanRepo.query!("ALTER TABLE oban_jobs RENAME TO oban_jobs_unreachable")

      assert :ok = ReleaseRunner.enqueue_or_log(release)
    end
  end

  describe "terminal releases" do
    test "are a no-op (idempotent re-delivery)" do
      release = plan(insert(:deployment))
      {:ok, _} = Releases.transition_release(release, :provisioning, [:planning])

      {:ok, _} =
        Releases.transition_release(Releases.get_release(release.id), :running, [:provisioning])

      assert :ok = ReleaseRunner.run(release.id, owner: "t4")
      refute_received {:run, _, _}
    end
  end
end
