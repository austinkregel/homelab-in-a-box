defmodule Homelab.Observability.StacksLinkTest do
  @moduledoc """
  Making a stack of apps that are there already, against a mocked daemon. The release is
  planned and not run (`Homelab.Observability.StackLinkDaemonTest` runs it on a real one).
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Backups, StackDaemon}
  alias Homelab.Deployments.{Deployment, Environment, EnvVar, Release, SpecBuilder}
  alias Homelab.Mocks.DockerClient
  alias Homelab.Observability.{StackMember, StackRoles, Stacks}

  setup :set_mox_global
  setup :verify_on_exit!

  @connect "/networks/homelab_tenant_observability/connect"
  @disconnect "/networks/homelab_tenant_observability/disconnect"
  @sources "/etc/grafana/provisioning/datasources"

  setup do
    StackDaemon.start()
    capture_writes()
    test_pid = self()

    # Traefik is not on the network, and a release is never run here.
    stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, []} end)

    stub(Homelab.Mocks.Orchestrator, :restart, fn id ->
      send(test_pid, {:restarted, id})
      :ok
    end)

    Req.Test.stub(StackDaemon, fn conn ->
      body =
        case conn.request_path do
          "/api/health" -> ~s({"version":"13.0.2"})
          "/metrics" -> ~s(vm_app_version{short_version="v1.56.0"} 1)
          _ -> ""
        end

      Plug.Conn.resp(conn, 200, body)
    end)

    %{space: insert(:tenant, name: "Observability", slug: "observability")}
  end

  # Each configuration written is sent to the test as `{:written, volume, path}`.
  defp capture_writes do
    test_pid = self()

    stub(DockerClient, :post, fn
      "/containers/create", body, _ ->
        {:ok, %{"Id" => hd(body["HostConfig"]["Mounts"])["Source"]}}

      path, _body, _ ->
        send(test_pid, {:posted, path})
        {:ok, ""}
    end)

    stub(DockerClient, :upload_archive, fn volume, "/", tar ->
      {:ok, files} = :erl_tar.extract({:binary, tar}, [:memory])

      for {path, contents} <- files,
          do: send(test_pid, {:written, volume, to_string(path), contents})

      :ok
    end)
  end

  defp written(acc \\ %{}) do
    receive do
      {:written, volume, path, contents} -> written(Map.put(acc, {volume, path}, contents))
    after
      0 -> acc
    end
  end

  defp app!(space, slug, image, attrs \\ %{}) do
    template = insert(:app_template, slug: slug, image: image, volumes: [], default_env: %{})

    insert(
      :deployment,
      Map.merge(
        %{
          tenant: space,
          app_template: template,
          domain: nil,
          status: :running,
          external_id: "c-#{slug}",
          volumes_override: []
        },
        Map.new(attrs)
      )
    )
  end

  defp grafana!(space) do
    app!(space, "graphs", "grafana/grafana:13.0.2",
      volumes_override: [
        %{"container_path" => "/var/lib/grafana", "type" => "volume", "source" => "gfdata"}
      ]
    )
  end

  defp own(roles \\ StackRoles.all()), do: Map.new(roles, &{&1, :own})

  defp link(space, parts, opts \\ %{}),
    do: Stacks.link(Map.merge(%{space: space.id, parts: parts, retention_days: 30}, opts))

  defp member(stack, role), do: Enum.find(stack.members, &(&1.role == role))
  defp row(deployment), do: Repo.get!(Deployment, deployment.id)

  defp deployed(release) do
    Enum.uniq(
      for %{type: type} = step when type in [:dependency_container, :app_container] <-
            release.steps,
          do: step.resource_handle["deployment_id"] || release.deployment_id
    )
  end

  describe "keeping an app" do
    setup %{space: space} do
      metrics = app!(space, "vm", "victoriametrics/victoria-metrics:v1.151.0")
      grafana = grafana!(space)
      parts = Map.merge(own(), %{metrics: {:use, metrics.id}, dashboards: {:use, grafana.id}})
      %{metrics: metrics, grafana: grafana, parts: parts}
    end

    test "leaves it as it is, and points the ones HIAB adds at it", context do
      %{space: space, metrics: metrics, grafana: grafana, parts: parts} = context
      user = insert(:user)
      before = row(metrics)

      assert {:ok, %{stack: stack, release: release, problems: []}} =
               link(space, parts, %{linked_by: user})

      assert {stack.tenant_id, stack.linked_by_id} == {space.id, user.id}
      assert member(stack, :metrics).deployment_id == metrics.id
      assert row(metrics) == before
      refute metrics.id in deployed(release)
      assert grafana.id in deployed(release)
      assert length(deployed(release)) == 9

      assert "-remoteWrite.url=http://homelab_observability_vm:8428/api/v1/write" in member(
               stack,
               :scraper
             ).deployment.command_override

      assert Stacks.endpoints(stack).metrics ==
               "http://homelab_observability_vm:8428/opentelemetry/v1/metrics"
    end

    test "gives its Grafana HIAB's data sources, which are not the app's data", context do
      %{space: space, grafana: grafana, parts: parts} = context
      assert {:ok, %{stack: stack}} = link(space, parts)

      changed = row(grafana)
      assert env_of(changed)["GF_PLUGINS_PREINSTALL"] == StackRoles.grafana_plugins(nil)

      assert [%{target: "/var/lib/grafana"}, %{target: @sources, source: sources}] =
               changed |> Repo.preload([:tenant, :app_template]) |> SpecBuilder.volumes()

      written = written()
      assert written[{sources, "etc/grafana/provisioning/datasources/hiab.yaml"}] =~ "vm:8428"
      refute Enum.any?(Map.keys(written), fn {volume, _} -> volume =~ "-vm-" end)

      assert [%{reason: :left_out}] =
               for(%{path: @sources} = m <- Backups.mount_coverage(changed), do: m)

      assert Stacks.config_current?(stack, member(stack, :dashboards))
      refute Stacks.own?(member(stack, :dashboards).deployment)
    end

    test "adds to the plugins its owner chose, which stay theirs", context do
      %{space: space, grafana: grafana, parts: parts} = context
      :ok = Environment.apply(grafana, [{:put, "GF_PLUGINS_PREINSTALL", "a-panel", secret: true}])

      assert {:ok, _} = link(space, parts)

      assert env_of(grafana)["GF_PLUGINS_PREINSTALL"] ==
               "a-panel," <> StackRoles.grafana_plugins(nil)

      assert [%{origin: :operator, secret: true}] = Repo.all(EnvVar) |> of(grafana)
    end

    test "leaves its Grafana's variables as they were when linking fails", context do
      %{space: space, grafana: grafana, parts: parts} = context
      stub(DockerClient, :upload_archive, fn _volume, "/", _ -> {:error, :enospc} end)

      for own <- [%{}, %{"GF_PLUGINS_PREINSTALL" => "a-panel"}] do
        {:ok, _} = Homelab.Deployments.update_deployment(row(grafana), %{env: own})
        before = Repo.all(EnvVar) |> of(grafana)

        assert link(space, parts) == {:error, :enospc}
        assert Repo.all(EnvVar) |> of(grafana) == before
        assert env_of(grafana) == own
      end
    end

    defp of(vars, deployment), do: Enum.filter(vars, &(&1.deployment_id == deployment.id))

    test "has HIAB on its network, and Traefik joins it for vmagent", context do
      %{space: space, parts: parts} = context
      StackDaemon.on_network(false)
      assert {:ok, _} = link(space, parts)
      assert_received {:posted, @connect}
      assert Stacks.scrape_networks() == ["homelab_tenant_observability"]
    end

    test "that HIAB cannot use links nothing", context do
      %{space: space, grafana: grafana, parts: parts} = context
      Req.Test.stub(StackDaemon, &Plug.Conn.resp(&1, 404, ""))
      before = row(grafana)

      assert {:error, {:apps_refused, [_, _]}} = link(space, parts)
      assert Stacks.get() == nil
      assert row(grafana) == before
      assert Repo.aggregate(Deployment, :count) == 2
    end

    test "that would lose its data links nothing", context do
      %{space: space, grafana: grafana, parts: parts} = context
      Repo.update!(Ecto.Changeset.change(grafana, volumes_override: []))

      assert link(space, parts) == {:error, {:grafana, :data_in_container}}
      assert Stacks.get() == nil
      assert Repo.aggregate(Deployment, :count) == 2
    end

    test "that is in another space, or deleted, is refused", %{space: space} do
      other = app!(insert(:tenant), "other", "victoriametrics/victoria-logs:v1.56.0")

      for id <- [other.id, 0],
          part <- [{:use, id}, {:own, replacing: id}],
          do: assert(link(space, %{logs: part}) == {:error, :app_not_found})

      assert link(%{id: 0}, %{logs: :own}) == {:error, :space_not_found}
      assert Repo.aggregate(Release, :count) == 0
    end
  end

  describe "replacing an app" do
    setup %{space: space} do
      %{
        metrics:
          app!(space, "victoria-metrics", "victoriametrics/victoria-metrics:v1.151.0",
            network_aliases_override: ["metrics"]
          )
      }
    end

    test "deploys the new one first, and it answers to the old one's names", context do
      %{space: space, metrics: old} = context

      assert {:ok, %{stack: stack, release: release}} =
               link(space, %{own() | metrics: {:own, replacing: old.id}})

      new = member(stack, :metrics).deployment
      assert new.id != old.id

      assert new.network_aliases_override ==
               ["homelab_observability_victoria-metrics", "metrics"]

      assert release.plan["kind"] == "replace"
      steps = Enum.map(Enum.sort_by(release.steps, & &1.position), & &1.type)
      assert Enum.take(steps, -2) == [:remove_replaced_app, :verify_public_url]

      step = Enum.find(release.steps, &(&1.type == :remove_replaced_app))
      assert step.resource_handle["deployment_id"] == old.id
      assert row(old).status == :running
    end

    test "that HIAB made is refused", %{space: space} do
      {:ok, %{stack: stack}} = link(space, own([:logs]))
      made = member(stack, :logs).deployment_id

      assert link(space, %{logs: {:own, replacing: made}}) == {:error, {:made_by_hiab, made}}
      assert Stacks.get().id == stack.id
    end

    test "is refused while it is being deployed, and changes nothing", context do
      %{space: space, metrics: old} = context

      Repo.insert!(%Release{
        status: hd(Release.active_statuses()),
        tenant_id: old.tenant_id,
        app_template_id: old.app_template_id,
        deployment_id: old.id
      })

      assert {:error, {:release_in_flight, _}} =
               link(space, %{own() | metrics: {:own, replacing: old.id}})

      assert Stacks.get() == nil
      assert Repo.all(Deployment) |> Enum.map(& &1.id) == [old.id]
    end
  end

  describe "the apps HIAB made for an earlier stack" do
    setup %{space: space} do
      {:ok, %{stack: stack, release: release}} = link(space, own())

      Repo.update!(Ecto.Changeset.change(release, status: :running))

      for %{deployment: d} <- stack.members,
          do: Repo.update!(Ecto.Changeset.change(d, external_id: "c-#{d.id}", status: :running))

      %{stack: Stacks.get()}
    end

    test "are used again with nothing to deploy", %{space: space, stack: stack} do
      image = member(stack, :metrics).deployment.app_template
      Repo.update!(Ecto.Changeset.change(image, image: "victoriametrics/victoria-metrics:v1.0.0"))
      assert :ok = Stacks.unlink()
      written()

      assert {:ok, %{stack: again, release: nil, problems: []}} = link(space, own())

      assert again.id != stack.id
      ids = fn stack -> stack.members |> Enum.map(&{&1.role, &1.deployment_id}) |> Enum.sort() end
      assert ids.(again) == ids.(stack)

      # What they run is theirs to update, and their configuration is written again.
      assert Repo.reload(image).image == "victoriametrics/victoria-metrics:v1.0.0"
      assert map_size(written()) == 6
    end

    test "are told where the app is that takes another's part", context do
      %{space: space, stack: stack} = context
      theirs = app!(space, "vm", "victoriametrics/victoria-metrics:v1.151.0")

      vmagent = member(stack, :scraper).deployment

      Repo.update!(
        Ecto.Changeset.change(vmagent,
          command_override: vmagent.command_override ++ ["-promscrape.maxScrapeSize=1GB"]
        )
      )

      assert {:ok, %{stack: linked, release: release}} =
               link(space, %{own() | metrics: {:use, theirs.id}})

      command = row(vmagent).command_override
      assert "-promscrape.maxScrapeSize=1GB" in command
      assert "-remoteWrite.url=http://homelab_observability_vm:8428/api/v1/write" in command
      assert Enum.count(command, &(&1 =~ "-remoteWrite.url=")) == 1

      # Only vmagent and vmalert are told of it on their command line. vmauth and Grafana
      # read it from their configuration, and Grafana only when it starts.
      assert Enum.sort(deployed(release)) ==
               Enum.sort([vmagent.id, member(stack, :rules).deployment_id])

      assert_received {:restarted, restarted}
      assert restarted == "c-#{member(linked, :dashboards).deployment_id}"
    end

    test "can be left out, and the space can change", %{stack: stack} do
      media = insert(:tenant, name: "Media", slug: "media")
      StackDaemon.sending(Stacks.endpoints(stack))
      :ok = Stacks.refresh_config()
      written()

      assert {:ok, %{stack: moved, release: %Release{}, problems: []}} =
               link(media, own([:metrics, :logs]))

      assert moved.tenant_id == media.id
      assert Enum.sort(Enum.map(moved.members, & &1.role)) == [:logs, :metrics]

      # HIAB is off the old network, and its rules are out of the old vmalert.
      assert_received {:posted, @disconnect}

      rules =
        for {{"homelab-observability-vmalert" <> _, _}, yaml} <- written(),
            do: YamlElixir.read_from_string!(yaml)["groups"]

      assert rules == [[], []]
      for m <- stack.members, do: assert(Repo.reload(m.deployment))
    end

    test "what could not be put right of the old stack is said", %{stack: stack} do
      media = insert(:tenant, slug: "media")

      stub(DockerClient, :upload_archive, fn volume, "/", _ ->
        if volume =~ "observability", do: {:error, :enospc}, else: :ok
      end)

      assert {:ok, %{problems: [:enospc]}} = link(media, own([:metrics]))
      assert Stacks.get().id != stack.id
    end

    test "are as they were when the new stack cannot be made", context do
      %{space: space, stack: stack} = context
      theirs = app!(space, "vm", "victoriametrics/victoria-metrics:v1.151.0")
      rows = fn -> Deployment |> Repo.all() |> Enum.sort_by(& &1.id) end
      before = rows.()
      members = Repo.all(StackMember)
      written()
      {:ok, refused} = Agent.start_link(fn -> false end)

      stub(DockerClient, :upload_archive, fn _volume, "/", _ ->
        if Agent.get_and_update(refused, &{&1, true}), do: :ok, else: {:error, :enospc}
      end)

      assert link(space, %{own() | metrics: {:use, theirs.id}}) == {:error, :enospc}

      assert Stacks.get().id == stack.id

      assert Enum.sort_by(Repo.all(StackMember), & &1.id) |> Enum.map(& &1.deployment_id) ==
               members |> Enum.sort_by(& &1.id) |> Enum.map(& &1.deployment_id)

      strip = fn rows -> Enum.map(rows, &Map.drop(&1, [:updated_at, :__meta__])) end
      assert strip.(rows.()) == strip.(before)
    end
  end

  test "HIAB leaves a network it only joined to ask when linking fails", %{space: space} do
    metrics = app!(space, "vm", "victoriametrics/victoria-metrics:v1.151.0")
    test_pid = self()
    StackDaemon.on_network(false)

    stub(DockerClient, :post, fn
      "/containers/create", _, _ ->
        {:error, :enospc}

      path, _, _ ->
        send(test_pid, {:posted, path})
        StackDaemon.on_network(path == @connect)
        {:ok, ""}
    end)

    assert {:error, _} =
             link(
               space,
               %{own([:logs, :query_router]) | logs: :own}
               |> Map.put(:metrics, {:use, metrics.id})
             )

    assert_received {:posted, @connect}
    assert_received {:posted, @disconnect}
    assert Stacks.get() == nil
  end
end
