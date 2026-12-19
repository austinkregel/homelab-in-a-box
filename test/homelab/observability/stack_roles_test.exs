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

  defp mounts(role, context \\ @context) do
    for v <- StackRoles.deployment(role, context).volumes_override,
        into: %{},
        do: {v["container_path"], {v["type"], v["source"], v["read_only"] == true}}
  end

  test "every app that needs a configuration mounts it read-only, and has files for it" do
    for role <- StackRoles.all() do
      case StackRoles.config_path(role) do
        nil ->
          assert StackRoles.files(role, @hosts) == []

        path ->
          assert %{^path => {"volume", nil, true}} = mounts(role)
          assert [_ | _] = StackRoles.files(role, @hosts)
      end
    end
  end

  test "every configuration file is YAML, and names only the apps it is said to read from" do
    for role <- StackRoles.all(), {path, contents} <- StackRoles.files(role, @hosts) do
      assert {:ok, %{} = _} = YamlElixir.read_from_string(contents), "#{role}: #{path}"

      named = for {other, host} <- @hosts, contents =~ host <> ":", do: other
      assert Enum.sort(named) == Enum.sort(StackRoles.reads_from(role)), "#{role}: #{path}"
    end
  end

  test "vmauth sends log queries to VictoriaLogs and everything else to VictoriaMetrics" do
    [{"auth.yml", yaml}] = StackRoles.files(:query_router, @hosts)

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

    assert Enum.sort(StackRoles.files(:rules, @hosts)) == Enum.sort(shipped)
    assert length(shipped) == 2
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
end
