defmodule Homelab.Deployments.NetnsStackPullFirstTest do
  @moduledoc """
  A network-namespace stack release pulls the image of every member, donor and
  children, before it replaces anything.
  """
  use Homelab.DataCase, async: false

  # Some releases here fail on purpose; the runner logs the rollback.
  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Netns, ReleaseRunner, Releases, SpecBuilder}

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 5)

    on_exit(fn ->
      Application.delete_env(:homelab, :ingress_proxy_ensurer)
      Application.delete_env(:homelab, :await_health_interval_ms)
    end)

    tenant = insert(:tenant, slug: "media")

    template = fn slug, image, attrs ->
      insert(
        :app_template,
        Keyword.merge(
          [
            slug: slug,
            image: image,
            image_origin: :registry,
            required_env: [],
            default_env: %{},
            volumes: [],
            ports: []
          ],
          attrs
        )
      )
    end

    donor =
      insert(:deployment,
        tenant: tenant,
        app_template:
          template.("gluetun", "qmcgaw/gluetun:latest",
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
        app_template: template.("sonarr", "linuxserver/sonarr:latest", exposure_mode: :service),
        domain: nil,
        network_parent_id: donor.id,
        netns_parent_external_id: "vpn-old",
        status: :running,
        external_id: "sonarr-old"
      )

    %{donor: donor, child: child}
  end

  # Every orchestrator call is reported to the test, in the order it was made. A pull of
  # an image in `unpullable` fails the way `ImageOrigin` reports it; so does a deploy of
  # one that was not given the id a pull returned, because `deploy/1` then starts with
  # the same pull.
  defp stub_orchestrator(unpullable) do
    test_pid = self()
    counter = :counters.new(1, [])

    stub(Homelab.Mocks.Orchestrator, :pull, fn spec ->
      send(test_pid, {:orchestrator, {:pull, spec.image}})

      if spec.image in unpullable,
        do: {:error, {:pull_failed, spec.image, :registry_unavailable}},
        else: {:ok, "sha256:" <> spec.image}
    end)

    stub(Homelab.Mocks.Orchestrator, :deploy, fn spec ->
      send(test_pid, {:orchestrator, {:deploy, spec.image}})

      if spec.image in unpullable and not Map.has_key?(spec, :image_id) do
        {:error, {:pull_failed, spec.image, :registry_unavailable}}
      else
        :counters.add(counter, 1, 1)
        {:ok, "#{spec.service_name}-#{:counters.get(counter, 1)}"}
      end
    end)

    stub(Homelab.Mocks.Orchestrator, :undeploy, fn id ->
      send(test_pid, {:orchestrator, {:undeploy, id}})
      :ok
    end)

    stub(Homelab.Mocks.Orchestrator, :get_service, fn id ->
      {:ok, %{id: id, state: :running, health: :healthy}}
    end)

    stub(Homelab.Mocks.Orchestrator, :publish, fn _id, _network -> :ok end)
    stub(Homelab.Mocks.Orchestrator, :unpublish, fn _id, _network -> :ok end)

    stub(Homelab.Mocks.Orchestrator, :set_aside_record, fn id ->
      {:ok, %{"id" => id, "name" => id, "restart_policy" => %{"Name" => "no"}, "running" => true}}
    end)

    stub(Homelab.Mocks.Orchestrator, :set_aside, fn %{"id" => id} ->
      send(test_pid, {:orchestrator, {:set_aside, id}})
      :ok
    end)

    stub(Homelab.Mocks.Orchestrator, :remove_set_aside, fn _record -> :ok end)
  end

  defp run_stack_release(donor) do
    {:ok, release} = Deployments.redeploy_netns_stack(donor)
    ReleaseRunner.run(release.id, owner: "oban-job-#{release.id}")
    Releases.get_release(release.id)
  end

  defp orchestrator_calls(acc \\ []) do
    receive do
      {:orchestrator, call} -> orchestrator_calls([call | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a child's image that cannot be pulled fails the release before the donor is replaced",
       %{donor: donor, child: child} do
    stub_orchestrator(["linuxserver/sonarr:latest"])

    release = run_stack_release(donor)

    assert release.status in [:rolled_back, :failed]
    assert release.error_message =~ "linuxserver/sonarr:latest"
    assert release.error_message =~ "registry_unavailable"

    # Nothing was deployed or removed: the pull is the only thing the stack saw.
    calls = orchestrator_calls()
    assert {:pull, "linuxserver/sonarr:latest"} in calls
    refute Enum.any?(calls, &match?({:set_aside, _}, &1)), "set aside: #{inspect(calls)}"
    refute Enum.any?(calls, &match?({:deploy, _}, &1)), "deployed: #{inspect(calls)}"
    refute Enum.any?(calls, &match?({:undeploy, _}, &1)), "removed: #{inspect(calls)}"

    # Both rows still name the containers that are running, and the child is still in
    # the namespace of the donor that is running.
    donor = Deployments.get_deployment!(donor.id)
    child = Deployments.get_deployment!(child.id)
    assert {donor.external_id, donor.status} == {"vpn-old", :running}
    assert {child.external_id, child.status} == {"sonarr-old", :running}
    assert child.netns_parent_external_id == "vpn-old"
    assert Netns.stale_children() == []

    # The failure is the pull step of the child whose image it is.
    failed_step = Enum.find(release.steps, &(&1.status == :failed))
    assert failed_step.type == :pull_image
    assert failed_step.resource_handle["deployment_id"] == child.id
  end

  test "a donor image that cannot be pulled fails the release before anything is replaced",
       %{donor: donor, child: child} do
    stub_orchestrator(["qmcgaw/gluetun:latest"])

    release = run_stack_release(donor)

    assert release.status in [:rolled_back, :failed]
    assert release.error_message =~ "qmcgaw/gluetun:latest"

    calls = orchestrator_calls()
    refute Enum.any?(calls, &match?({:deploy, _}, &1)), "deployed: #{inspect(calls)}"
    assert Deployments.get_deployment!(donor.id).external_id == "vpn-old"
    assert Deployments.get_deployment!(child.id).external_id == "sonarr-old"
  end

  test "every member's image is pulled before the first container is deployed", %{
    donor: donor,
    child: child
  } do
    stub_orchestrator([])

    release = run_stack_release(donor)
    assert release.status == :running

    calls = orchestrator_calls()
    {pulls, rest} = Enum.split_while(calls, &match?({:pull, _}, &1))

    assert Enum.sort(pulls) ==
             [{:pull, "linuxserver/sonarr:latest"}, {:pull, "qmcgaw/gluetun:latest"}]

    assert [{:deploy, "qmcgaw/gluetun:latest"}, {:deploy, "linuxserver/sonarr:latest"}] ==
             Enum.filter(rest, &match?({:deploy, _}, &1))

    child = Deployments.get_deployment!(child.id)
    assert child.netns_parent_external_id == Deployments.get_deployment!(donor.id).external_id

    # A completed pull step still names its deployment, and records the image it pulled
    # and the id the pull returned for it.
    assert release.steps
           |> Enum.filter(&(&1.type == :pull_image))
           |> Enum.sort_by(& &1.position)
           |> Enum.map(&{&1.status, &1.resource_handle}) == [
             {:completed,
              %{
                "deployment_id" => donor.id,
                "image" => "qmcgaw/gluetun:latest",
                "image_id" => "sha256:qmcgaw/gluetun:latest"
              }},
             {:completed,
              %{
                "deployment_id" => child.id,
                "image" => "linuxserver/sonarr:latest",
                "image_id" => "sha256:linuxserver/sonarr:latest"
              }}
           ]
  end

  # The child's spec cannot be built until its donor has a container, but its image is
  # known without one, so the pull does not depend on the donor running.
  test "a stack whose donor has no container still pulls every image first", %{
    donor: donor,
    child: child
  } do
    {:ok, donor} = Deployments.update_deployment(donor, %{external_id: nil, status: :failed})
    stub_orchestrator(["linuxserver/sonarr:latest"])

    release = run_stack_release(donor)

    assert release.status in [:rolled_back, :failed]
    assert release.error_message =~ "linuxserver/sonarr:latest"

    calls = orchestrator_calls()
    refute Enum.any?(calls, &match?({:deploy, _}, &1)), "deployed: #{inspect(calls)}"
    assert Deployments.get_deployment!(child.id).external_id == "sonarr-old"
  end

  # The same rule the container step applies: a row with no container is marked failed
  # with the reason, or nothing would ever move it off `:pending`.
  test "a child with no container whose pull fails is marked failed with the reason", %{
    donor: donor,
    child: child
  } do
    {:ok, _} = Deployments.update_deployment(child, %{external_id: nil, status: :pending})
    stub_orchestrator(["linuxserver/sonarr:latest"])

    run_stack_release(donor)

    child = Deployments.get_deployment!(child.id)
    assert child.status == :failed
    assert child.error_message =~ "linuxserver/sonarr:latest"
    assert child.error_message =~ "registry_unavailable"

    # The donor, which has a container, keeps naming it.
    assert Deployments.get_deployment!(donor.id).external_id == "vpn-old"
  end

  describe "SpecBuilder.image_spec/1" do
    test "is the image and source build/1 puts in the spec", %{child: child} do
      child = Deployments.get_deployment!(child.id)
      {:ok, spec} = SpecBuilder.build(child)

      assert SpecBuilder.image_spec(child) ==
               %{image: spec.image, image_source: spec.image_source}

      assert SpecBuilder.image_spec(child) ==
               %{image: "linuxserver/sonarr:latest", image_source: :registry}
    end

    test "answers for a child whose donor has no container, which build/1 refuses", %{
      donor: donor,
      child: child
    } do
      {:ok, _} = Deployments.update_deployment(donor, %{external_id: nil})
      child = Deployments.get_deployment!(child.id)

      assert {:error, {:netns_donor_not_running, _}} = SpecBuilder.build(child)
      assert %{image: "linuxserver/sonarr:latest"} = SpecBuilder.image_spec(child)
    end
  end
end
