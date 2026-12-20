defmodule Homelab.Observability.StackInstallDaemonTest do
  @moduledoc """
  Installs the observability stack on a real daemon and reads back what its apps collect
  (`:integration`; see `Homelab.LiveStack`). Traefik is the real one, with the metrics flags
  HIAB starts it with.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 900_000

  import Homelab.Factory
  import Homelab.LiveStack

  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.{Infrastructure, Observability, SelfContainer, StackDaemon, SwarmTestDaemon}
  alias Homelab.Observability.{Delivery, StackRoles, Stacks}

  @space "stacktest"
  @network "homelab_tenant_stacktest"
  @traefik "traefik:v3.6"

  setup do
    self = start!(@space)
    SwarmTestDaemon.pull!(@traefik)

    start_container!("homelab-traefik", %{
      "Image" => @traefik,
      "Cmd" => ["--api.insecure=true", "--metrics.prometheus=true", "--ping=true"]
    })

    %{self: self}
  end

  test "the installed stack collects every app's metrics and logs, and evaluates HIAB's rules",
       %{self: self} do
    assert {:ok, %{stack: stack, release: release}} =
             Stacks.install(%{
               space: %{name: "Stack test", slug: @space},
               retention_days: 7
             })

    run!(release)

    assert :ok = Infrastructure.sync_traefik_tenant_networks()
    assert @network in Infrastructure.traefik_networks()

    assert :ok = SelfContainer.join(@network)
    assert :ok = SelfContainer.join(@network)

    deploy_demo_app!(stack.tenant)

    # vmagent scrapes both, and cAdvisor says which app a container belongs to.
    assert eventually(fn -> query(self, "min by (job) (up)") end, fn series ->
             Enum.sort(for %{"metric" => m, "value" => [_, v]} <- series, do: {m["job"], v}) ==
               [{"cadvisor", "1"}, {"traefik", "1"}]
           end)

    assert eventually(
             fn ->
               query(
                 self,
                 ~s(container_memory_working_set_bytes{container_label_homelab_tenant="#{@space}",container_label_homelab_app="demo"})
               )
             end,
             &match?([%{"metric" => %{"container_label_homelab_deployment_id" => _}}], &1)
           )

    assert eventually(
             fn ->
               ask(
                 self,
                 :logs,
                 "/select/logsql/query?limit=5&query=" <>
                   URI.encode_www_form(
                     ~s({"attrs.homelab.tenant"="#{@space}","attrs.homelab.app"="demo"})
                   )
               )
             end,
             &(&1 =~ "hello from the demo")
           )

    # What Settings › Observability shows, from the stores themselves.
    assert eventually(fn -> Delivery.newest_log_line(stack) end, &recent?/1)
    assert eventually(fn -> Delivery.newest_container_sample(stack) end, &recent?/1)

    for signal <- [:traces, :metrics, :logs],
        do: assert(Delivery.unreachable(stack, signal) == nil)

    assert Delivery.log_coverage() == {:ok, %{running: 11, collected: 11}}

    # HIAB does not send to the stack yet, so there is no rule that could say it is down.
    assert rules(self) == %{}
    StackDaemon.put_env(Observability, Stacks.endpoints(stack))
    assert :ok = Stacks.refresh_config()

    # Both rule files are loaded and evaluated through the one data source, and an alert
    # that fires reaches Alertmanager: nothing here sends HIAB's metrics, so HIAB is down.
    assert eventually(fn -> rules(self) end, fn rules ->
             %{"HIABDown" => "ok", "HIABErrorLogs" => "ok"} =
               Map.take(rules, ~w(HIABDown HIABErrorLogs))

             Enum.all?(Map.values(rules), &(&1 == "ok"))
           end)

    # It fires once it has held for two minutes.
    assert eventually(fn -> ask(self, :alerts, "/api/v2/alerts") end, &(&1 =~ "HIABDown"), 300)

    grafana = Enum.find(stack.members, &(&1.role == :dashboards)).deployment
    password = grafana.env_overrides["GF_SECURITY_ADMIN_PASSWORD"]
    assert String.length(password) == 32
    login = "Authorization: Basic " <> Base.encode64("admin:#{password}")

    for source <- ~w(hiab-metrics hiab-logs hiab-traces) do
      assert eventually(
               fn -> ask(self, :dashboards, "/api/datasources/uid/#{source}/health", login) end,
               &(&1 =~ ~s("status":"OK"))
             ),
             "Grafana cannot read #{source}"
    end

    # Writing the same configuration again leaves Grafana running; a new one restarts it.
    started = started_at(grafana)
    assert :ok = Stacks.refresh_config()
    assert started_at(grafana) == started

    Homelab.Repo.update_all(Homelab.Observability.StackMember, set: [config_digest: "older"])
    assert :ok = Stacks.refresh_config()
    assert started_at(grafana) != started

    # Turned off, HIAB and Traefik leave the network and vmalert has no rules of HIAB's. The
    # stand-in joins again to ask it.
    assert :ok = Stacks.disable()
    refute @network in networks(self_name())
    refute @network in networks("homelab-traefik")
    assert :ok = SelfContainer.join(@network)
    assert eventually(fn -> rules(self) end, &(&1 == %{}))

    assert :ok = Stacks.unlink()
    assert Stacks.get() == nil

    for m <- stack.members, do: assert(started_at(m.deployment))
    assert helpers_left() == []
  end

  defp networks(container) do
    assert {:ok, %{"NetworkSettings" => %{"Networks" => networks}}} =
             Client.get("/containers/#{container}/json")

    Map.keys(networks)
  end

  defp recent?({:ok, %DateTime{} = at}), do: abs(DateTime.diff(DateTime.utc_now(), at)) < 120
  defp recent?(_none_or_error), do: false

  defp deploy_demo_app!(tenant) do
    template =
      insert(:app_template,
        slug: "demo",
        image: HelperContainer.image(),
        exposure_mode: :service,
        command: ["sh", "-c", "while true; do echo hello from the demo; sleep 1; done"],
        volumes: [],
        ports: [],
        health_check: %{},
        default_env: %{}
      )

    deploy!(insert(:deployment, tenant: tenant, app_template: template, domain: nil))
  end

  defp ask(self, role, path, header \\ "Accept: */*"),
    do: get(self, @space, StackRoles.template(role).slug, role, path, header)

  defp query(self, promql) do
    case Jason.decode(ask(self, :metrics, "/api/v1/query?query=" <> URI.encode_www_form(promql))) do
      {:ok, %{"data" => %{"result" => series}}} -> series
      _ -> []
    end
  end

  # Each rule's name and its health.
  defp rules(self) do
    case Jason.decode(ask(self, :rules, "/api/v1/rules")) do
      {:ok, %{"data" => %{"groups" => groups}}} ->
        for group <- groups, rule <- group["rules"], into: %{}, do: {rule["name"], rule["health"]}

      _ ->
        %{}
    end
  end
end
