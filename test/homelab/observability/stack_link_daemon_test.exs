defmodule Homelab.Observability.StackLinkDaemonTest do
  @moduledoc """
  Makes a stack of real apps that are there already: a Grafana and a VictoriaLogs that are
  kept, and a VictoriaMetrics that is replaced (`:integration`; see `Homelab.LiveStack`).
  """
  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 900_000

  import Homelab.Factory
  import Homelab.LiveStack

  alias Homelab.Deployments.{Deployment, SpecBuilder}
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Observability.{ReplacedApps, StackLink, StackRoles, Stacks}
  alias Homelab.{SelfContainer, SwarmTestDaemon}

  @space "linktest"
  @baked "hiabtest/grafana/grafana-oss:baked"
  @login "Authorization: Basic " <> Base.encode64("admin:theirs")

  setup do
    self = start!(@space)
    tenant = insert(:tenant, name: "Link test", slug: @space)

    metrics =
      app!(tenant, "victoria-metrics", "victoriametrics/victoria-metrics:v1.151.0",
        command: ["-storageDataPath=/storage", "-httpListenAddr=:8428"],
        volumes: ["/storage"]
      )

    logs = logs_app!(tenant, "logs", StackRoles.template(:logs).image)
    bake_grafana!()

    grafana =
      app!(tenant, "graphs", @baked,
        env: %{"GF_SECURITY_ADMIN_PASSWORD" => "theirs"},
        volumes: ["/var/lib/grafana"],
        origin: :host_only
      )

    for app <- [metrics, logs, grafana], do: deploy!(app)
    %{self: self, tenant: tenant, metrics: metrics, logs: logs}
  end

  defp logs_app!(tenant, slug, image) do
    app!(tenant, slug, image,
      command: ["-storageDataPath=/storage", "-httpListenAddr=:9428"],
      volumes: ["/storage"]
    )
  end

  defp app!(tenant, slug, image, opts) do
    template =
      insert(:app_template,
        slug: slug,
        name: slug,
        image: image,
        image_origin: opts[:origin] || :registry,
        exposure_mode: :service,
        command: opts[:command],
        default_env: opts[:env] || %{},
        volumes: for(path <- opts[:volumes], do: %{"container_path" => path}),
        ports: [],
        health_check: %{},
        resource_limits: %{}
      )

    insert(:deployment, tenant: tenant, app_template: template, domain: nil)
  end

  # A Grafana with a data source of its own in its image, as a Dockerfile would add one. An
  # empty volume mounted over the folder would hide it.
  defp bake_grafana! do
    image = StackRoles.template(:dashboards).image
    SwarmTestDaemon.pull!(image)
    id = SwarmTestDaemon.create_container!("hiabtest-bake", %{"Image" => image})

    source = """
    apiVersion: 1
    datasources:
      - {name: baked, uid: baked, type: prometheus, access: proxy, url: "http://baked:9090"}
    """

    path = "etc/grafana/provisioning/datasources/baked.yaml"
    assert :ok = HelperContainer.put_files(id, [{path, source}])
    [repo, tag] = String.split(@baked, ":")
    assert {:ok, _} = Client.post("/commit?container=#{id}&repo=#{repo}&tag=#{tag}", %{})
  end

  # The uids of Grafana's data sources.
  defp sources(self) do
    case Jason.decode(get(self, @space, "graphs", :dashboards, "/api/datasources", @login)) do
      {:ok, sources} when is_list(sources) -> sources |> Enum.map(& &1["uid"]) |> Enum.sort()
      other -> other
    end
  end

  defp add_source!(self, uid) do
    source =
      Jason.encode!(%{
        name: uid,
        uid: uid,
        type: "prometheus",
        access: "proxy",
        url: "http://m:1"
      })

    json = ["--header", "Content-Type: application/json", "--post-data", source]
    answer = fetch(self, "http://homelab_#{@space}_graphs:3000/api/datasources", @login, json)
    assert answer =~ "Datasource added"
  end

  defp volumes do
    filters = URI.encode(Jason.encode!(%{"name" => ["homelab-#{@space}-"]}))
    assert {:ok, %{"Volumes" => volumes}} = Client.get("/volumes?filters=#{filters}")
    Enum.map(volumes || [], & &1["Name"])
  end

  test "keeps what is kept, deletes what is replaced, and everything reaches the stack",
       %{self: self, tenant: tenant, metrics: metrics, logs: logs} do
    assert :ok = SelfContainer.join(SpecBuilder.tenant_network(tenant))
    assert eventually(fn -> sources(self) end, &(&1 == ["baked"]))
    add_source!(self, "mine")
    logs_started = started_at(logs)

    assert {:ok, [%{volumes: [%{name: data, size: size, folder: nil}]}]} =
             ReplacedApps.read([Repo.preload(metrics, [:tenant, :app_template])])

    assert data in volumes()
    assert is_integer(size) and size > 0

    link = StackLink.new(tenant.id)
    assert {link.metrics_app, link.logs_app} == {to_string(metrics.id), to_string(logs.id)}

    assert {:ok, %{stack: stack, release: release, problems: []}} =
             StackLink.run(link, %{"metrics_action" => "replace", "retention_days" => "7"}, nil)

    # The old one runs until the new one has taken its place.
    assert started_at(metrics)
    run!(release)

    assert Repo.get(Deployment, metrics.id) == nil
    refute data in volumes()
    assert started_at(logs) == logs_started

    # What sent to the old one's name reaches the new one.
    new = Enum.find(stack.members, &(&1.role == :metrics)).deployment.app_template
    assert new.slug != "victoria-metrics"
    [_name, version] = String.split(new.image, ":")

    assert eventually(
             fn -> get(self, @space, "victoria-metrics", :metrics, "/metrics") end,
             &(&1 =~ ~s(short_version="#{version}"))
           )

    # Grafana has HIAB's data sources beside the one in its image and the one in its data.
    all = ~w(baked hiab-logs hiab-metrics hiab-traces mine)
    assert eventually(fn -> sources(self) end, &(&1 == all))

    for source <- ~w(hiab-metrics hiab-logs hiab-traces) do
      path = "/api/datasources/uid/#{source}/health"

      assert eventually(
               fn -> get(self, @space, "graphs", :dashboards, path, @login) end,
               &(&1 =~ ~s("status":"OK"))
             ),
             "Grafana cannot read #{source}"
    end

    # vmagent writes to the new store, and vlagent to the one that was kept.
    up = "/api/v1/query?query=" <> URI.encode_www_form(~s(up{job="cadvisor"} == 1))

    assert eventually(
             fn -> get(self, @space, new.slug, :metrics, up) end,
             &(&1 =~ ~s("job":"cadvisor"))
           )

    lines =
      "/select/logsql/query?limit=1&query=" <>
        URI.encode_www_form(~s({"attrs.homelab.tenant"="#{@space}"}))

    assert eventually(fn -> get(self, @space, "logs", :logs, lines) end, &(&1 =~ "_msg"))

    # Unlinked and linked again, nothing has to be deployed, and the data is still there.
    assert :ok = Stacks.unlink()

    assert {:ok, %{release: nil, problems: []}} =
             StackLink.run(StackLink.new(tenant.id), %{}, nil)

    assert started_at(logs) == logs_started
    assert eventually(fn -> sources(self) end, &(&1 == all))
    assert helpers_left() == []
  end

  test "an app HIAB cannot use is named, and nothing is changed", %{tenant: tenant} do
    old = logs_app!(tenant, "old-logs", "victoriametrics/victoria-logs:v1.52.0")
    deploy!(old)
    apps = Repo.aggregate(Deployment, :count)

    assert {:error, {:apps_refused, reasons}} =
             StackLink.run(StackLink.new(tenant.id), %{"logs_app" => to_string(old.id)}, nil)

    assert Enum.any?(reasons, &(&1 =~ "VictoriaLogs is 1.52.0"))
    assert Stacks.get() == nil
    assert Repo.aggregate(Deployment, :count) == apps
  end
end
