defmodule Homelab.Services.NetnsDonorHealthTest do
  @moduledoc """
  What health handling does to a VPN donor with a declared healthcheck, and to the
  containers living in its namespace: the event listener's health events and the
  reconciler's convergence and deploy timeout, pass after pass at their real thresholds.

  A gluetun donor reports unhealthy while its tunnel is down, at start and whenever the
  tunnel drops. Health handling may cut the donor's own route and show it as not ready;
  it must never fail it, and never ask the orchestrator to remove, replace or restart
  anything, because every child is pinned to the donor's container.

  The orchestrator is a strict mock: `deploy`, `undeploy` and `restart` are not stubbed,
  so a pass that calls one fails the test.
  """
  use Homelab.DataCase, async: false
  use Oban.Testing, repo: Homelab.ObanRepo

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Repo
  alias Homelab.Services.{DockerEventListener, Reconciler}

  @moduletag :capture_log

  @tick_s 20

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)
    Application.delete_env(:homelab, :reconciler)

    {:ok, health} = Agent.start_link(fn -> :healthy end)

    Homelab.Mocks.Orchestrator
    |> stub(:publish, fn _id, _network -> :ok end)
    |> stub(:unpublish, fn _id, _network -> :ok end)
    |> stub(:get_service, fn id -> {:ok, svc(id, Agent.get(health, & &1))} end)
    |> stub(:list_services, fn ->
      {:ok,
       [
         svc("donor-c", Agent.get(health, & &1)),
         svc("sonarr-c", :none),
         svc("radarr-c", :none)
       ]}
    end)

    tenant = insert(:tenant, slug: "media")

    donor_template =
      insert(:app_template,
        slug: "gluetun",
        netns_donor_kind: "gluetun",
        health_check: %{"command" => "true"}
      )

    donor =
      insert(:deployment,
        tenant: tenant,
        app_template: donor_template,
        domain: nil,
        status: :running,
        external_id: "donor-c"
      )

    children =
      for slug <- ["sonarr", "radarr"] do
        insert(:deployment,
          tenant: tenant,
          app_template: insert(:app_template, slug: slug, health_check: %{}),
          domain: nil,
          network_parent_id: donor.id,
          status: :running,
          external_id: "#{slug}-c",
          netns_parent_external_id: "donor-c"
        )
      end

    %{health: health, donor: donor, children: children}
  end

  defp svc(id, health) do
    %{
      id: id,
      name: id,
      state: :running,
      health: health,
      replicas: 1,
      image: "#{id}:1",
      labels: %{"homelab.managed" => "true"}
    }
  end

  defp report(ctx, health), do: Agent.update(ctx.health, fn _ -> health end)

  # Moves every timestamp stored on the stack's rows `seconds` into the past, which is
  # what they look like once that much wall-clock time has gone by.
  defp advance_clock!(ctx, seconds) do
    ids = [ctx.donor.id | Enum.map(ctx.children, & &1.id)]

    %{rows: rows} =
      Repo.query!("""
      SELECT column_name FROM information_schema.columns
      WHERE table_name = 'deployments' AND data_type LIKE 'timestamp%'
      """)

    set =
      Enum.map_join(rows, ", ", fn [column] ->
        ~s["#{column}" = "#{column}" - ($1::int * interval '1 second')]
      end)

    Repo.query!("UPDATE deployments SET #{set} WHERE id = ANY($2)", [seconds, ids])
  end

  defp tick!(ctx) do
    advance_clock!(ctx, @tick_s)
    :ok = Reconciler.sync_now()
  end

  defp ticks!(ctx, seconds) do
    for _ <- 1..div(seconds, @tick_s), do: tick!(ctx)
    :ok
  end

  defp status(deployment), do: Deployments.get_deployment!(deployment.id).status

  # Each child still runs, pinned to the donor container it was created against, and the
  # donor's row still names that container.
  defp assert_children_pinned(ctx) do
    assert Deployments.get_deployment!(ctx.donor.id).external_id == "donor-c"

    for child <- ctx.children do
      row = Deployments.get_deployment!(child.id)
      assert row.status == :running
      assert row.netns_parent_external_id == "donor-c"
    end
  end

  # --- the event listener's stream, fed without a daemon ----------------------------

  defp start_listener do
    resp = %Req.Response{
      status: 200,
      headers: %{},
      body: %Req.Response.Async{
        pid: self(),
        ref: make_ref(),
        stream_fun: fn _ref, message ->
          case message do
            {:fake_chunks, chunks} -> {:ok, chunks}
            _ -> :unknown
          end
        end,
        cancel_fun: fn _ref -> :ok end
      }
    }

    stub(Homelab.Mocks.DockerClient, :stream_events, fn _filters, _opts -> {:ok, resp} end)
    pid = start_supervised!({DockerEventListener, [docker_client: Homelab.Mocks.DockerClient]})
    _ = :sys.get_state(pid)
    assert %{connected: true} = :sys.get_state(pid)
    pid
  end

  defp health_event(pid, donor, status) do
    event = %{
      "Type" => "container",
      "Action" => "health_status: #{status}",
      "Actor" => %{
        "ID" => "donor-c",
        "Attributes" => %{"homelab.deployment_id" => to_string(donor.id)}
      }
    }

    send(pid, {:fake_chunks, [{:data, Jason.encode!(event) <> "\n"}]})
    _ = :sys.get_state(pid)
    :ok
  end

  describe "a running donor whose tunnel drops" do
    test "is shown not ready while unhealthy, never failed, and is running again once healthy",
         ctx do
      listener = start_listener()
      start_supervised!({Reconciler, interval: :manual})

      report(ctx, :unhealthy)
      health_event(listener, ctx.donor, "unhealthy")
      assert status(ctx.donor) == :deploying

      # Ten minutes of reconciler passes with the tunnel down.
      ticks!(ctx, 600)

      assert status(ctx.donor) == :deploying
      assert_children_pinned(ctx)

      report(ctx, :healthy)
      health_event(listener, ctx.donor, "healthy")

      assert status(ctx.donor) == :running
      assert_children_pinned(ctx)
    end

    test "that only the reconciler sees unhealthy is demoted, never failed, and comes back",
         ctx do
      start_supervised!({Reconciler, interval: :manual})

      report(ctx, :unhealthy)
      tick!(ctx)
      assert status(ctx.donor) == :deploying

      ticks!(ctx, 600)

      assert status(ctx.donor) == :deploying
      assert_children_pinned(ctx)

      report(ctx, :healthy)
      tick!(ctx)

      assert status(ctx.donor) == :running
      assert_children_pinned(ctx)
    end
  end

  describe "a donor that is unhealthy when it starts" do
    test "is running once its tunnel comes up inside the deploy timeout, never failed", ctx do
      {:ok, _} = Deployments.update_status(ctx.donor, :pending)
      {:ok, _} = Deployments.transition_status(ctx.donor, :deploying, [:pending])

      listener = start_listener()
      start_supervised!({Reconciler, interval: :manual})

      report(ctx, :starting)
      tick!(ctx)
      report(ctx, :unhealthy)
      health_event(listener, ctx.donor, "unhealthy")

      # 100 s in: not ready yet, inside the timeout.
      ticks!(ctx, 80)
      assert status(ctx.donor) == :deploying

      report(ctx, :healthy)
      health_event(listener, ctx.donor, "healthy")
      tick!(ctx)

      assert status(ctx.donor) == :running
      assert_children_pinned(ctx)
    end
  end
end
