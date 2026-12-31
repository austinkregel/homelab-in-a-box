defmodule Homelab.Services.ReconcilerDockerRequestsTest do
  @moduledoc """
  What a pass of the reconciler asks Docker about apps whose routes are as they should be,
  and what it does about one whose route is not.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments.RouteNetwork
  alias Homelab.Infrastructure
  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Services.Reconciler
  alias Homelab.StackDaemon
  alias Homelab.Test.{DeployedLabels, NetnsDaemon}

  @moduletag :capture_log

  setup :set_mox_global

  setup do
    StackDaemon.put_env(:orchestrator, DockerEngine)
    StackDaemon.put_env(:docker_client, Homelab.Mocks.DockerClient)
    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)

    NetnsDaemon.put_container(daemon, "traefik", Infrastructure.traefik_container(), [
      Infrastructure.internal_network()
    ])

    %{daemon: daemon, tenant: insert(:tenant, slug: "media")}
  end

  # An app that runs on its route network, with Traefik on it too.
  defp app(ctx, slug) do
    template = insert(:app_template, slug: slug, exposure_mode: :public)

    app =
      insert(:deployment,
        tenant: ctx.tenant,
        app_template: template,
        domain: "#{slug}.example.com",
        status: :running,
        external_id: "c-#{slug}"
      )

    network = RouteNetwork.name(app)
    NetnsDaemon.put_container(ctx.daemon, "c-#{slug}", slug, ["homelab_tenant_media", network])

    NetnsDaemon.put_labels(ctx.daemon, "c-#{slug}", DeployedLabels.of(app))

    NetnsDaemon.set_networks(ctx.daemon, "traefik", [network | networks(ctx.daemon, "traefik")])
    app
  end

  defp networks(daemon, id),
    do: Enum.find(NetnsDaemon.containers(daemon), &(&1.id == id)).networks

  defp requests_of_a_pass(daemon) do
    _before = NetnsDaemon.requests(daemon)
    :ok = Reconciler.sync_now()
    NetnsDaemon.requests(daemon)
  end

  test "are as many for many apps as for one", ctx do
    app(ctx, "app0")
    start_supervised!({Reconciler, interval: :manual})
    # It makes a pass of its own when it starts.
    :ok = Reconciler.sync_now()
    for_one = requests_of_a_pass(ctx.daemon)

    for n <- 1..12, do: app(ctx, "app#{n}")
    # The restart policy of a container is read the first time it is seen.
    :ok = Reconciler.sync_now()
    assert requests_of_a_pass(ctx.daemon) == for_one
    assert Enum.all?(for_one, &match?({:get, _path}, &1))
  end

  test "put an app and Traefik back on the network they share", ctx do
    [one, other] = for slug <- ["one", "other"], do: app(ctx, slug)
    NetnsDaemon.set_networks(ctx.daemon, "c-one", ["homelab_tenant_media"])
    without = networks(ctx.daemon, "traefik") -- [RouteNetwork.name(other)]
    NetnsDaemon.set_networks(ctx.daemon, "traefik", without)

    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now()

    assert RouteNetwork.name(one) in networks(ctx.daemon, "c-one")
    assert RouteNetwork.name(other) in networks(ctx.daemon, "traefik")
  end

  test "take an app without its guard off it, once", ctx do
    app = app(ctx, "one")
    {:ok, _} = Homelab.Deployments.update_deployment(app, %{exposure_mode_override: "private"})

    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now()
    assert networks(ctx.daemon, "c-one") == ["homelab_tenant_media"]

    refute Enum.any?(requests_of_a_pass(ctx.daemon), &match?({:post, _path}, &1))
  end
end
