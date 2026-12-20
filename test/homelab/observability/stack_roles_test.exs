defmodule Homelab.Observability.StackRolesTest do
  use ExUnit.Case, async: true

  alias Homelab.Observability.StackRoles

  @hosts Map.new(StackRoles.all(), &{&1, "homelab_obs_#{&1}"})

  @context %{
    hosts: @hosts,
    retention_days: 30,
    docker_root: "/data/docker",
    grafana_domain: nil
  }

  @received [:traces, :metrics, :logs]

  defp files(role), do: StackRoles.files(role, @hosts, @received)

  defp mounts(role, context \\ @context) do
    for v <- StackRoles.deployment(role, context).volumes_override,
        into: %{},
        do: {v["container_path"], {v["type"], v["source"], v["read_only"] == true}}
  end

  test "every app that needs a configuration mounts it read-only, and has files for it" do
    for role <- StackRoles.all() do
      case StackRoles.config_path(role) do
        nil ->
          assert files(role) == []

        path ->
          assert %{^path => {"volume", nil, true}} = mounts(role)
          assert [_ | _] = files(role)
      end
    end
  end

  test "every configuration file is YAML, and names only the apps it is said to read from" do
    for role <- StackRoles.all(), {path, contents} <- files(role) do
      assert {:ok, %{} = _} = YamlElixir.read_from_string(contents), "#{role}: #{path}"

      named = for {other, host} <- @hosts, contents =~ host <> ":", do: other
      assert Enum.sort(named) == Enum.sort(StackRoles.reads_from(role)), "#{role}: #{path}"
    end
  end

  test "vmauth sends log queries to VictoriaLogs and everything else to VictoriaMetrics" do
    [{"auth.yml", yaml}] = files(:query_router)

    assert YamlElixir.read_from_string!(yaml) == %{
             "unauthorized_user" => %{
               "url_map" => [
                 %{
                   "src_paths" => ["/select/logsql/.*"],
                   "url_prefix" => "http://homelab_obs_logs:9428"
                 },
                 %{"src_paths" => ["/.*"], "url_prefix" => "http://homelab_obs_metrics:8428"}
               ]
             }
           }
  end

  test "vmalert gets the rules HIAB ships" do
    shipped =
      for path <- Path.wildcard("priv/vmalert/*.rules.yml"),
          do: {Path.basename(path), File.read!(path)}

    assert Enum.sort(files(:rules)) == Enum.sort(shipped)
    assert length(shipped) == 2
  end

  test "the rules on a signal HIAB does not send are empty, in the same files" do
    groups = fn received ->
      for {file, yaml} <- StackRoles.files(:rules, @hosts, received),
          into: %{},
          do: {file, length(YamlElixir.read_from_string!(yaml)["groups"])}
    end

    assert groups.([]) == %{"hiab.rules.yml" => 0, "hiab-logs.rules.yml" => 0}
    assert groups.([:metrics]) == %{"hiab.rules.yml" => 1, "hiab-logs.rules.yml" => 0}
    assert groups.([:logs]) == %{"hiab.rules.yml" => 0, "hiab-logs.rules.yml" => 1}
  end

  # cAdvisor asks the daemon where its data is, and finds no containers anywhere else.
  test "cAdvisor has the daemon's data folder at its own path, and no writable mount" do
    mounts = mounts(:containers)

    assert mounts["/data/docker"] == {"bind", "/data/docker", true}
    assert mounts["/rootfs/data/docker"] == {"bind", "/data/docker", true}
    assert mounts["/var/run/docker.sock"] == {"bind", "/var/run/docker.sock", true}
    assert Enum.all?(Map.values(mounts), fn {"bind", _, read_only?} -> read_only? end)
  end

  test "vlagent reads the container logs under the daemon's data folder" do
    assert mounts(:log_collector)["/var/lib/docker/containers"] ==
             {"bind", "/data/docker/containers", true}
  end

  test "metrics, logs and traces are all kept as long as was asked for" do
    for role <- [:metrics, :logs, :traces] do
      command = StackRoles.deployment(role, %{@context | retention_days: 90}).command_override
      assert "-retentionPeriod=90d" in command
      assert "-httpListenAddr=:#{StackRoles.port(role)}" in command
    end
  end

  test "only Grafana can have an address" do
    for role <- StackRoles.all() -- [:dashboards] do
      assert StackRoles.template(role).exposure_mode == :service
      refute Map.has_key?(StackRoles.deployment(role, @context), :domain)
    end

    grafana = StackRoles.deployment(:dashboards, %{@context | grafana_domain: "g.example.test"})
    assert StackRoles.template(:dashboards).exposure_mode == :private
    assert grafana.domain == "g.example.test"
    assert grafana.env_overrides["GF_SERVER_ROOT_URL"] == "https://g.example.test"

    refute Map.has_key?(
             StackRoles.deployment(:dashboards, @context).env_overrides,
             "GF_SERVER_ROOT_URL"
           )
  end

  test "Grafana's admin password is made up for each install" do
    [one, other] =
      for _ <- 1..2,
          do:
            StackRoles.deployment(:dashboards, @context).env_overrides[
              "GF_SECURITY_ADMIN_PASSWORD"
            ]

    assert String.length(one) == 32
    assert one != other
  end

  describe "an app somebody else set up" do
    test "is known by its image, whichever registry and tag it comes from" do
      for {image, role} <- %{
            "victoriametrics/victoria-metrics:v1.151.0" => :metrics,
            "docker.io/victoriametrics/victoria-logs" => :logs,
            "quay.io/victoriametrics/victoria-traces:v0.11.1" => :traces,
            "registry.lan:5000/mirror/victoriametrics/vmauth:latest" => :query_router,
            "quay.io/prometheus/alertmanager:v0.28.0" => :alerts,
            "victoriametrics/vmalert:v1.151.0@sha256:abc" => :rules,
            "victoriametrics/vmagent" => :scraper,
            "gcr.io/cadvisor/cadvisor:v0.49.1" => :containers,
            "victoriametrics/vlagent:v1.56.0" => :log_collector,
            "grafana/grafana:12.4.0" => :dashboards
          },
          do: assert(StackRoles.role_of(image) == role, image)

      for image <- [nil, "grafana/loki:3", "notgrafana/grafana-x", "postgres:17"],
          do: assert(StackRoles.role_of(image) == nil, inspect(image))
    end

    test "every app of the stack is one it would recognise" do
      for role <- StackRoles.all(),
          do: assert(StackRoles.role_of(StackRoles.template(role).image) == role)
    end

    test "needs at least the roles its configuration names" do
      for role <- StackRoles.all(),
          do: assert(StackRoles.reads_from(role) -- StackRoles.needs(role) == [], "#{role}")
    end
  end

  test "the versions HIAB installs are ones it would accept" do
    for role <- StackRoles.all(), {requirement, _words} <- [StackRoles.version_needed(role)] do
      version = String.trim_leading(StackRoles.template(role).version, "v")
      assert Version.match?(version, requirement), "#{role} #{version}"
    end
  end

  test "Grafana keeps the plugins it has, and the version of one HIAB would add" do
    ours = StackRoles.grafana_plugins(nil)
    assert [_metrics, _logs] = String.split(ours, ",")
    assert StackRoles.grafana_plugins(ours) == ours

    assert StackRoles.grafana_plugins("a-panel, victoriametrics-logs-datasource@9.0.0") ==
             "a-panel, victoriametrics-logs-datasource@9.0.0," <> hd(String.split(ours, ","))
  end

  describe "point_at/3" do
    test "changes the addresses in a command and nothing else" do
      made = StackRoles.command(:rules, %{hosts: @hosts})
      edited = ["-evaluationInterval=5s" | List.delete_at(made, 0)] ++ ["-notifier.url.extra=1"]
      moved = Map.new(@hosts, fn {role, host} -> {role, host <> "-new"} end)

      pointed = StackRoles.point_at(edited, :rules, moved)

      assert "-evaluationInterval=5s" in pointed
      assert "-notifier.url.extra=1" in pointed
      assert "-notifier.url=http://homelab_obs_alerts-new:9093" in pointed
      assert "-datasource.url=http://homelab_obs_query_router-new:8427" in pointed
      refute Enum.any?(pointed, &(&1 =~ ~r/homelab_obs_\w+:/))
    end

    test "is the role's own command when the app has none, and leaves other roles alone" do
      assert StackRoles.point_at(nil, :scraper, @hosts) ==
               StackRoles.command(:scraper, %{hosts: @hosts})

      assert StackRoles.point_at(["-retentionPeriod=7d"], :metrics, @hosts) ==
               ["-retentionPeriod=7d"]
    end
  end
end
