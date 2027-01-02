defmodule Homelab.Observability.StacksTest do
  @moduledoc """
  Installing the observability stack against a mocked daemon. Nothing is deployed here: the
  release is planned and enqueued (`StackInstallDaemonTest` runs it on a real one).
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Backups, Infrastructure, Observability, Tenants}
  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments.{Deployment, SpecBuilder}
  alias Homelab.Mocks.DockerClient
  alias Homelab.Observability.{Stack, StackMember, StackRoles, Stacks}

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    :ok
  end

  # A daemon outside Swarm that has every network and image it is asked about. Each file
  # written is sent to the test as `{:written, volume, path, contents}`.
  defp daemon(overrides \\ %{}) do
    test_pid = self()

    info =
      Map.get(overrides, :info, %{
        "DockerRootDir" => "/data/docker",
        "Swarm" => %{"LocalNodeState" => "inactive"}
      })

    stub(DockerClient, :get, fn
      "/info", _ -> {:ok, info}
      "/networks/" <> _, _ -> {:ok, %{"Driver" => "bridge"}}
      "/images/" <> _, _ -> {:ok, %{"Id" => "sha256:helper"}}
      "/containers/json" <> _, _ -> {:ok, []}
      path, _ -> {:error, {:not_found, path}}
    end)

    stub(DockerClient, :post, fn "/containers/create", body, _ ->
      assert [%{"Type" => "volume", "Source" => volume, "Target" => "/config"}] =
               body["HostConfig"]["Mounts"]

      {:ok, %{"Id" => volume}}
    end)

    stub(DockerClient, :delete, fn "/containers/" <> _, _ -> {:ok, ""} end)

    upload =
      Map.get(overrides, :upload, fn volume, "/", tar ->
        {:ok, files} = :erl_tar.extract({:binary, tar}, [:memory])

        for {path, contents} <- files,
            do: send(test_pid, {:written, volume, to_string(path), contents})

        :ok
      end)

    stub(DockerClient, :upload_archive, upload)
  end

  defp install!(opts \\ %{}) do
    %{space: %{name: "Observability", slug: "observability"}, retention_days: 30}
    |> Map.merge(opts)
    |> Stacks.install()
  end

  defp member(stack, role), do: Enum.find(stack.members, &(&1.role == role))

  defp written(acc \\ []) do
    receive do
      {:written, volume, path, _contents} -> written([{volume, path} | acc])
    after
      0 -> Enum.sort(acc)
    end
  end

  # How many groups of rules the last write of each file left in vmalert's volume.
  defp written_rule_groups(acc \\ %{}) do
    receive do
      {:written, _volume, "config/" <> file, contents} ->
        acc =
          if String.ends_with?(file, ".rules.yml"),
            do: Map.put(acc, file, length(YamlElixir.read_from_string!(contents)["groups"])),
            else: acc

        written_rule_groups(acc)
    after
      0 -> acc
    end
  end

  @no_rules %{"hiab.rules.yml" => 0, "hiab-logs.rules.yml" => 0}

  # What HIAB has been sending since it started.
  defp sending(config) do
    previous = Application.get_env(:homelab, Observability)
    Application.put_env(:homelab, Observability, config)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, Observability, previous),
        else: Application.delete_env(:homelab, Observability)
    end)
  end

  # HIAB in a container on `networks`, with no Traefik. Every request that changes what is
  # on a network is sent to the test.
  defp hiab_on(networks) do
    test_pid = self()
    hostname = System.get_env("HOSTNAME")
    System.put_env("HOSTNAME", "a1b2c3d4e5f6")

    on_exit(fn ->
      if hostname, do: System.put_env("HOSTNAME", hostname), else: System.delete_env("HOSTNAME")
    end)

    stub(DockerClient, :get, fn
      "/info", _ -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      "/images/" <> _, _ -> {:ok, %{"Id" => "sha256:helper"}}
      "/containers/json" <> _, _ -> {:ok, []}
      "/containers/homelab-traefik/json", _ -> {:error, {:not_found, "homelab-traefik"}}
      "/containers/a1b2c3d4e5f6/json", _ -> {:ok, on_networks(networks)}
    end)

    stub(DockerClient, :post, fn
      "/containers/create", body, _ ->
        {:ok, %{"Id" => hd(body["HostConfig"]["Mounts"])["Source"]}}

      "/networks/" <> _ = path, _, _ ->
        send(test_pid, {:posted, path})
        {:ok, ""}
    end)
  end

  defp on_networks(networks),
    do: %{"NetworkSettings" => %{"Networks" => Map.new(networks, &{&1, %{}})}}

  describe "install/1" do
    test "creates the ten apps in a new space, and deploys them in one release" do
      daemon()
      user = insert(:user)

      assert {:ok, %{stack: stack, release: release}} =
               install!(%{linked_by: user, grafana_domain: "grafana.example.test"})

      assert stack.enabled
      assert {stack.retention_days, stack.linked_by_id} == {30, user.id}
      assert stack.tenant.slug == "observability"
      assert Enum.sort(Enum.map(stack.members, & &1.role)) == Enum.sort(StackRoles.all())

      grafana = member(stack, :dashboards).deployment
      assert release.deployment_id == grafana.id
      assert grafana.domain == "grafana.example.test"

      created =
        for %{type: type} = step when type in [:dependency_container, :app_container] <-
              Enum.sort_by(release.steps, & &1.position),
            do: step.resource_handle["deployment_id"] || release.deployment_id

      assert created == Enum.map(StackRoles.all(), &member(stack, &1).deployment_id)
    end

    test "writes each app's configuration into the volume that app mounts" do
      daemon()
      assert {:ok, %{stack: stack}} = install!()

      assert written() == [
               {"homelab-observability-alertmanager-etc-hiab", "config/alertmanager.yml"},
               {"homelab-observability-grafana-etc-grafana-provisioning",
                "config/datasources/hiab.yaml"},
               {"homelab-observability-vmagent-etc-hiab", "config/scrape.yml"},
               {"homelab-observability-vmalert-etc-hiab", "config/hiab-logs.rules.yml"},
               {"homelab-observability-vmalert-etc-hiab", "config/hiab.rules.yml"},
               {"homelab-observability-vmauth-etc-hiab", "config/auth.yml"}
             ]

      for member <- stack.members do
        assert is_binary(member.config_digest) == is_binary(StackRoles.config_path(member.role))
      end
    end

    test "every app can be built, at the names the others reach it by" do
      daemon()
      assert {:ok, %{stack: stack}} = install!()

      for %{role: role, deployment: deployment} <- stack.members do
        assert {:ok, spec} = SpecBuilder.build(deployment, acme_ready?: false)
        assert spec.network == "homelab_tenant_observability"
        assert spec.service_name == "homelab_observability_#{StackRoles.template(role).slug}"
        assert spec.ports == []
      end

      {:ok, vmalert} = SpecBuilder.build(member(stack, :rules).deployment, acme_ready?: false)
      assert "-datasource.url=http://homelab_observability_vmauth:8427" in vmalert.command
    end

    # Production has a Grafana and a vmagent of its own, and slugs are unique.
    test "an app already called what one of the stack's is keeps its name" do
      daemon()
      insert(:app_template, slug: "grafana")
      insert(:app_template, slug: "grafana-2")

      assert {:ok, %{stack: stack}} = install!()
      assert member(stack, :dashboards).deployment.app_template.slug == "grafana-3"
      assert member(stack, :metrics).deployment.app_template.slug == "victoria-metrics"
    end

    test "goes into a space that is there already" do
      daemon()
      tenant = insert(:tenant, slug: "media")
      assert {:ok, %{stack: %{tenant_id: id}}} = install!(%{space: tenant.id})
      assert id == tenant.id
      assert install!(%{space: tenant.id}) == {:error, :stack_exists}
    end

    test "the host's folders and what HIAB writes are left out of backups, and data is not" do
      daemon()
      assert {:ok, %{stack: stack}} = install!()

      for %{role: role, deployment: deployment} <- stack.members do
        left_out = for %{reason: :left_out, path: p} <- Backups.mount_coverage(deployment), do: p

        read_only =
          for %{"read_only" => true, "container_path" => p} <- deployment.volumes_override, do: p

        assert Enum.sort(left_out) == Enum.sort(read_only), "#{role}"
      end

      assert [%{path: "/storage", state: :unprotected}] =
               Backups.mount_coverage(member(stack, :metrics).deployment)
    end

    # HIAB sends nothing until it restarts, and its rule for being down would fire.
    test "leaves HIAB's alert rules out until HIAB sends to the stack" do
      daemon()
      assert {:ok, %{stack: stack}} = install!()
      assert written_rule_groups() == @no_rules

      assert :ok = Stacks.refresh_config()
      assert written_rule_groups() == @no_rules

      sending(Stacks.endpoints(stack))
      assert :ok = Stacks.refresh_config()
      assert written_rule_groups() == %{"hiab.rules.yml" => 1, "hiab-logs.rules.yml" => 1}

      sending(%{traces: nil, metrics: "http://elsewhere:8428/v1/metrics", logs: nil})
      assert :ok = Stacks.refresh_config()
      assert written_rule_groups() == @no_rules
    end

    test "is refused in the space that has the apps of an unlinked stack" do
      daemon()
      assert {:ok, %{stack: stack}} = install!()
      Repo.delete!(stack)

      assert install!(%{space: stack.tenant_id}) == {:error, :stack_apps_in_space}
      assert {:ok, _} = install!(%{space: insert(:tenant).id})
    end

    test "leaves nothing behind when a configuration cannot be written" do
      daemon(%{upload: fn _, _, _ -> {:error, :enospc} end})

      assert install!() == {:error, :enospc}
      assert Repo.all(Stack) == []
      assert Repo.all(StackMember) == []
      assert Repo.all(Deployment) == []
      assert Tenants.get_tenant_by_slug("observability") == {:error, :not_found}
    end

    test "leaves a space that was there before when it fails" do
      daemon(%{upload: fn _, _, _ -> {:error, :enospc} end})
      tenant = insert(:tenant)

      assert install!(%{space: tenant.id}) == {:error, :enospc}
      assert {:ok, _} = Tenants.get_tenant(tenant.id)
    end

    test "creates nothing when the daemon does not say where its data is" do
      daemon(%{info: %{}})
      assert install!() == {:error, :docker_root_unknown}
      assert Repo.all(AppTemplate) == []
    end

    test "can be repeated once the stack's apps are deleted, with the same templates" do
      daemon()
      assert {:ok, %{stack: first}} = install!()
      assert install!() == {:error, :stack_exists}

      for m <- first.members, do: Repo.delete!(m.deployment)

      assert {:ok, %{stack: second}} = install!(%{space: first.tenant_id, retention_days: 7})
      assert second.id != first.id

      templates = fn stack ->
        Enum.sort(Enum.map(stack.members, & &1.deployment.app_template_id))
      end

      assert templates.(second) == templates.(first)
      assert "-retentionPeriod=7d" in member(second, :metrics).deployment.command_override
    end
  end

  describe "while there is a stack" do
    test "Traefik is on its network to be scraped, and leaves once it is off" do
      daemon()
      test_pid = self()
      assert {:ok, %{stack: stack}} = install!()

      traefik_on = fn networks ->
        stub(DockerClient, :get, fn "/containers/homelab-traefik/json", _ ->
          {:ok,
           %{"Id" => "t", "NetworkSettings" => %{"Networks" => Map.new(networks, &{&1, %{}})}}}
        end)

        stub(DockerClient, :post, fn path, _body, _ ->
          send(test_pid, {:posted, path})
          {:ok, ""}
        end)
      end

      traefik_on.(["homelab-iab-internal"])
      assert :ok = Infrastructure.sync_traefik_tenant_networks()
      assert_received {:posted, "/networks/homelab_tenant_observability/connect"}

      traefik_on.(["homelab-iab-internal", "homelab_tenant_observability"])
      assert :ok = Infrastructure.sync_traefik_tenant_networks()
      refute_received {:posted, _}

      Repo.update!(Ecto.Changeset.change(stack, enabled: false))
      assert :ok = Infrastructure.sync_traefik_tenant_networks()
      assert_received {:posted, "/networks/homelab_tenant_observability/disconnect"}
    end

    test "each signal goes to the app that stores it" do
      daemon()
      assert {:ok, %{stack: stack}} = install!()

      assert Stacks.endpoints(stack) == %{
               traces:
                 "http://homelab_observability_victoria-traces:10428/insert/opentelemetry/v1/traces",
               metrics:
                 "http://homelab_observability_victoria-metrics:8428/opentelemetry/v1/metrics",
               logs:
                 "http://homelab_observability_victoria-logs:9428/insert/opentelemetry/v1/logs"
             }

      Repo.delete!(member(stack, :traces).deployment)
      assert %{traces: nil, metrics: "http" <> _} = Stacks.endpoints(Stacks.get())
    end
  end

  describe "turning it off and on" do
    setup do
      daemon()
      {:ok, %{stack: stack}} = install!()
      sending(Stacks.endpoints(stack))
      :ok = Stacks.refresh_config()
      written_rule_groups()
      hiab_on(["homelab-iab-internal", "homelab_tenant_observability"])
      %{stack: stack}
    end

    test "disabling takes out HIAB's rules and takes HIAB off the network, and keeps the apps",
         %{stack: stack} do
      assert :ok = Stacks.disable()

      refute Stacks.get().enabled
      assert written_rule_groups() == @no_rules
      assert_received {:posted, "/networks/homelab_tenant_observability/disconnect"}
      assert Stacks.label_log_lines(%{}) == %{}
      assert Enum.sort(Enum.map(Stacks.get().members, & &1.id)) == Enum.sort(ids(stack.members))
    end

    test "what does not work when disabling is returned, and the rest is done" do
      stub(DockerClient, :upload_archive, fn _, _, _ -> {:error, :enospc} end)

      assert Stacks.disable() == {:error, [:enospc]}
      refute Stacks.get().enabled
      assert_received {:posted, "/networks/homelab_tenant_observability/disconnect"}
    end

    test "enabling is for HIAB's next start" do
      assert :ok = Stacks.disable()
      sending(%{traces: nil, metrics: nil, logs: nil})
      hiab_on(["homelab-iab-internal"])
      written_rule_groups()
      assert :ok = Stacks.enable()

      assert Stacks.get().enabled
      assert %{log_labels: [_ | _]} = Stacks.label_log_lines(%{})
      refute_received {:posted, "/networks/homelab_tenant_observability/connect"}
      assert written_rule_groups() == %{}
    end

    # It is still configured to send there, so nothing else would bring it back.
    test "enabling again before HIAB restarted puts it and its rules back" do
      assert :ok = Stacks.disable()
      hiab_on(["homelab-iab-internal"])
      written_rule_groups()
      assert :ok = Stacks.enable()

      assert_received {:posted, "/networks/homelab_tenant_observability/connect"}
      assert written_rule_groups() == %{"hiab.rules.yml" => 1, "hiab-logs.rules.yml" => 1}
    end

    test "what does not work when enabling is returned" do
      assert :ok = Stacks.disable()
      stub(DockerClient, :upload_archive, fn _, _, _ -> {:error, :enospc} end)
      assert Stacks.enable() == {:error, [:enospc]}
      assert Stacks.get().enabled
    end

    test "unlinking forgets the stack and leaves its apps", %{stack: stack} do
      assert :ok = Stacks.unlink()

      assert Stacks.get() == nil
      assert Repo.all(StackMember) == []
      assert written_rule_groups() == @no_rules

      assert Enum.sort(ids(Repo.all(Deployment))) ==
               Enum.sort(Enum.map(stack.members, & &1.deployment_id))
    end

    test "a stack that cannot be disabled is not unlinked" do
      stub(DockerClient, :upload_archive, fn _, _, _ -> {:error, :enospc} end)

      assert Stacks.unlink() == {:error, [:enospc]}
      refute Stacks.get().enabled
    end

    test "there is nothing to do without a stack", %{stack: stack} do
      Repo.delete!(stack)

      for fun <- [&Stacks.enable/0, &Stacks.disable/0, &Stacks.unlink/0],
          do: assert(fun.() == {:error, :no_stack})
    end

    defp ids(records), do: Enum.map(records, & &1.id)
  end

  describe "next_config/1" do
    @off %{traces: nil, metrics: nil, logs: nil}

    setup do
      daemon()
      {:ok, %{stack: stack}} = install!()
      %{stack: stack}
    end

    test "is the stack while it is enabled, and nothing without one", %{stack: stack} do
      assert Stacks.next_config(stack) == Stacks.endpoints(stack)
      assert Stacks.next_config(%{stack | enabled: false}) == @off
      assert Stacks.next_config(nil) == @off
    end

    test "is the environment's whenever it has an endpoint", %{stack: stack} do
      name = "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"
      System.put_env(name, "http://elsewhere:8428/v1/metrics")
      on_exit(fn -> System.delete_env(name) end)

      config = %{@off | metrics: "http://elsewhere:8428/v1/metrics"}
      assert Stacks.next_config(stack) == config
      assert Stacks.next_config(nil) == config
    end
  end

  describe "config_current?/2" do
    test "is whether what was last written is what would be written now" do
      daemon()
      {:ok, %{stack: stack}} = install!()
      current = fn role -> Stacks.config_current?(Stacks.get(), member(Stacks.get(), role)) end

      assert current.(:rules)
      assert current.(:dashboards)

      # HIAB sends to the stack now, so its rules would be in.
      sending(Stacks.endpoints(stack))
      refute current.(:rules)
      :ok = Stacks.refresh_config()
      assert current.(:rules)

      # vmagent scrapes cAdvisor.
      Repo.delete!(member(stack, :containers).deployment)
      refute current.(:scraper)
      assert current.(:dashboards)
    end
  end

  describe "refresh_config/0" do
    setup do
      daemon()
      {:ok, %{stack: stack}} = install!()
      written()

      for %{deployment: d} <- stack.members,
          do: Repo.update!(Ecto.Changeset.change(d, external_id: "c-#{d.id}", status: :running))

      %{stack: stack}
    end

    defp expect_restarts do
      test_pid = self()

      stub(Homelab.Mocks.Orchestrator, :restart, fn id ->
        send(test_pid, {:restarted, id})
        :ok
      end)
    end

    defp restarted(acc \\ []) do
      receive do
        {:restarted, id} -> restarted([id | acc])
      after
        0 -> Enum.sort(acc)
      end
    end

    test "writes every configuration again, and restarts nothing that has not changed" do
      expect_restarts()
      assert :ok = Stacks.refresh_config()
      assert length(written()) == 6
      assert restarted() == []
    end

    test "restarts only the apps that read their configuration once", %{stack: stack} do
      expect_restarts()
      Repo.update_all(StackMember, set: [config_digest: "older"])

      assert :ok = Stacks.refresh_config()

      assert restarted() ==
               Enum.sort(
                 for role <- [:alerts, :dashboards],
                     do: "c-#{member(stack, role).deployment_id}"
               )

      assert :ok = Stacks.refresh_config()
      assert restarted() == []
    end

    test "an app that could not be restarted is restarted the next time", %{stack: stack} do
      Repo.update_all(StackMember, set: [config_digest: "older"])
      dashboards = member(stack, :dashboards)
      busy = "c-#{dashboards.deployment_id}"

      stub(Homelab.Mocks.Orchestrator, :restart, fn id ->
        if id == busy, do: {:error, :busy}, else: :ok
      end)

      assert {:error, [{%{role: :dashboards}, :busy}]} = Stacks.refresh_config()

      expect_restarts()
      assert :ok = Stacks.refresh_config()
      assert restarted() == [busy]
    end

    test "an app that reads from a deleted one keeps its configuration", %{stack: stack} do
      expect_restarts()
      Repo.delete!(member(stack, :containers).deployment)

      assert {:error, [{%{role: :scraper}, {:apps_deleted, [:containers]}}]} =
               Stacks.refresh_config()

      written = Enum.map(written(), &elem(&1, 1))
      refute "config/scrape.yml" in written
      assert "config/auth.yml" in written
    end

    test "one that cannot be written does not stop the others, and is tried again as new" do
      daemon(%{
        upload: fn volume, "/", _tar ->
          if volume =~ "grafana", do: {:error, :enospc}, else: :ok
        end
      })

      expect_restarts()
      Repo.update_all(StackMember, set: [config_digest: "older"])

      assert {:error, [{%{role: :dashboards}, :enospc}]} = Stacks.refresh_config()
      assert Repo.get_by!(StackMember, role: :dashboards).config_digest == "older"
      assert Repo.get_by!(StackMember, role: :rules).config_digest != "older"
    end

    test "does nothing while the stack is off", %{stack: stack} do
      Repo.update!(Ecto.Changeset.change(stack, enabled: false))
      assert :ok = Stacks.refresh_config()
      assert written() == []
    end
  end
end
