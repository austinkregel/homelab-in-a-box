defmodule Homelab.Observability.StackInstallDaemonTest do
  @moduledoc """
  Installs the observability stack on a real daemon and reads back what its apps collect
  (`:integration`; see `Homelab.SwarmTestDaemon`).

  An `alpine` container stands in for HIAB's own: it joins the stack's network the way
  HIAB does, and the stack is queried from inside it, since none of its apps publishes a
  port. Traefik is the real one, with the metrics flags HIAB starts it with.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 900_000

  import Homelab.Factory

  alias Homelab.{Deployments, Infrastructure, Observability, SelfContainer}
  alias Homelab.Deployments.{ReleaseRunner, Releases}
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Observability.{Delivery, StackRoles, Stacks}
  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.SwarmTestDaemon

  @space "stacktest"
  @network "homelab_tenant_stacktest"
  @traefik "traefik:v3.6"

  setup do
    SwarmTestDaemon.use!(global: true)
    SwarmTestDaemon.pull!(HelperContainer.image())
    SwarmTestDaemon.pull!(@traefik)

    previous = Application.get_env(:homelab, :orchestrator)
    Application.put_env(:homelab, :orchestrator, DockerEngine)
    hostname = System.get_env("HOSTNAME")

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, previous)

      if hostname, do: System.put_env("HOSTNAME", hostname), else: System.delete_env("HOSTNAME")
      clean_up()
    end)

    start!("homelab-traefik", %{
      "Image" => @traefik,
      "Cmd" => ["--api.insecure=true", "--metrics.prometheus=true", "--ping=true"]
    })

    self =
      start!("hiabtest-self", %{
        "Image" => HelperContainer.image(),
        "Cmd" => ["sleep", "100000"]
      })

    System.put_env("HOSTNAME", String.slice(self, 0, 12))
    %{self: self}
  end

  defp start!(name, body) do
    id = SwarmTestDaemon.create_container!(name, body)
    assert {:ok, _} = Client.post("/containers/#{id}/start")
    id
  end

  # Straight to the daemon's URL: the client's own configuration is put back by the time
  # this runs.
  defp clean_up do
    url = System.fetch_env!("HOMELAB_TEST_DOCKER_URL")
    of_the_space = Jason.encode!(%{"name" => ["homelab_#{@space}_"]})

    %{body: containers} =
      Req.get!("#{url}/containers/json", params: [all: true, filters: of_the_space])

    for %{"Id" => id} <- containers, do: delete!("#{url}/containers/#{id}?force=true&v=true")

    for name <- ["homelab-traefik", "hiabtest-self"],
        do: delete!("#{url}/containers/#{name}?force=true&v=true")

    delete!("#{url}/networks/#{@network}")

    %{body: %{"Volumes" => volumes}} =
      Req.get!("#{url}/volumes",
        params: [filters: Jason.encode!(%{"name" => ["homelab-#{@space}-"]})]
      )

    for %{"Name" => name} <- volumes || [], do: delete!("#{url}/volumes/#{name}")
  end

  defp delete!(url) do
    assert {:ok, %Req.Response{status: status}} = Req.delete(url, retry: false)
    assert status in [200, 204, 404]
  end

  test "the installed stack collects every app's metrics and logs, and evaluates HIAB's rules",
       %{self: self} do
    assert {:ok, %{stack: stack, release: release}} =
             Stacks.install(%{
               space: %{name: "Stack test", slug: @space},
               retention_days: 7
             })

    assert :ok = ReleaseRunner.run(release.id, owner: "t")
    release = Releases.get_release(release.id)
    assert {release.status, failed_steps(release)} == {:running, []}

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
               get(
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
    asked_from(self)
    assert eventually(fn -> Delivery.newest_log_line(stack) end, &recent?/1)
    assert eventually(fn -> Delivery.newest_container_sample(stack) end, &recent?/1)

    for signal <- [:traces, :metrics, :logs],
        do: assert(Delivery.unreachable(stack, signal) == nil)

    assert Delivery.log_coverage() == {:ok, %{running: 11, collected: 11}}

    # HIAB does not send to the stack yet, so there is no rule that could say it is down.
    assert rules(self) == %{}
    send_to(Stacks.endpoints(stack))
    assert :ok = Stacks.refresh_config()

    # Both rule files are loaded and evaluated through the one data source, and an alert
    # that fires reaches Alertmanager: nothing here sends HIAB's metrics, so HIAB is down.
    assert eventually(fn -> rules(self) end, fn rules ->
             %{"HIABDown" => "ok", "HIABErrorLogs" => "ok"} =
               Map.take(rules, ~w(HIABDown HIABErrorLogs))

             Enum.all?(Map.values(rules), &(&1 == "ok"))
           end)

    # It fires once it has held for two minutes.
    assert eventually(fn -> get(self, :alerts, "/api/v2/alerts") end, &(&1 =~ "HIABDown"), 300)

    grafana = Enum.find(stack.members, &(&1.role == :dashboards)).deployment
    password = grafana.env_overrides["GF_SECURITY_ADMIN_PASSWORD"]
    assert String.length(password) == 32
    login = "Authorization: Basic " <> Base.encode64("admin:#{password}")

    for source <- ~w(hiab-metrics hiab-logs hiab-traces) do
      assert eventually(
               fn -> get(self, :dashboards, "/api/datasources/uid/#{source}/health", login) end,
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
    refute @network in networks("hiabtest-self")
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

  # HIAB asks the stack over its network, which the test is not on: its requests are made
  # from the container standing in for HIAB's.
  defp asked_from(self) do
    put_env(Delivery,
      plug: fn conn ->
        url = "http://#{conn.host}:#{conn.port}#{conn.request_path}?#{conn.query_string}"
        body = fetch(self, url)
        Plug.Conn.resp(conn, if(body =~ ~r/^wget: /m, do: 502, else: 200), body)
      end
    )
  end

  defp send_to(endpoints), do: put_env(Observability, endpoints)

  defp put_env(key, value) do
    previous = Application.get_env(:homelab, key)
    Application.put_env(:homelab, key, value)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, key, previous),
        else: Application.delete_env(:homelab, key)
    end)
  end

  defp failed_steps(release) do
    for step <- release.steps,
        step.status not in [:completed, :skipped],
        do: {step.type, step.status, step.reason_message}
  end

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

    demo = insert(:deployment, tenant: tenant, app_template: template, domain: nil)
    assert {:ok, release} = Deployments.deploy_release(Deployments.get_deployment!(demo.id))
    assert :ok = ReleaseRunner.run(release.id, owner: "t")
    assert Releases.get_release(release.id).status == :running
  end

  defp started_at(deployment) do
    %{external_id: id} = Deployments.get_deployment!(deployment.id)

    assert {:ok, %{"State" => %{"StartedAt" => at, "Running" => true}}} =
             Client.get("/containers/#{id}/json")

    at
  end

  defp helpers_left do
    filters = URI.encode(Jason.encode!(%{"label" => ["homelab.helper"]}))
    assert {:ok, containers} = Client.get("/containers/json?all=true&filters=#{filters}")
    containers
  end

  # -- asking the stack, from the container that stands in for HIAB's --

  defp query(self, promql) do
    case Jason.decode(get(self, :metrics, "/api/v1/query?query=" <> URI.encode_www_form(promql))) do
      {:ok, %{"data" => %{"result" => series}}} -> series
      _ -> []
    end
  end

  # Each rule's name and its health.
  defp rules(self) do
    case Jason.decode(get(self, :rules, "/api/v1/rules")) do
      {:ok, %{"data" => %{"groups" => groups}}} ->
        for group <- groups, rule <- group["rules"], into: %{}, do: {rule["name"], rule["health"]}

      _ ->
        %{}
    end
  end

  defp get(self, role, path, header \\ "Accept: */*") do
    host = "homelab_#{@space}_#{StackRoles.template(role).slug}"
    fetch(self, "http://#{host}:#{StackRoles.port(role)}#{path}", header)
  end

  defp fetch(self, url, header \\ "Accept: */*") do
    assert {:ok, %{"Id" => exec}} =
             Client.post("/containers/#{self}/exec", %{
               "Cmd" => ["wget", "-qO-", "--header", header, url],
               "Tty" => true,
               "AttachStdout" => true,
               "AttachStderr" => true
             })

    assert {:ok, output} = Client.post("/exec/#{exec}/start", %{"Tty" => true, "Detach" => false})
    if is_binary(output), do: output, else: Jason.encode!(output)
  end

  # What was collected is searchable some seconds after it arrives: a scrape is every 15 s
  # and a rule is evaluated every 30 s to a minute.
  defp eventually(ask, done?, tries \\ 180) do
    answer = ask.()

    cond do
      matches?(done?, answer) -> true
      tries == 0 -> flunk("never got the expected answer; the last was: #{inspect(answer)}")
      true -> Process.sleep(1_000) && eventually(ask, done?, tries - 1)
    end
  end

  defp matches?(done?, answer) do
    done?.(answer)
  rescue
    MatchError -> false
  end
end
