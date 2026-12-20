defmodule HomelabWeb.SettingsLinkStackTest do
  @moduledoc """
  Linking and changing the observability stack in Settings › Observability.
  `Homelab.Observability.StacksLinkTest` covers what linking does.
  """
  use HomelabWeb.ConnCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Deployments.{Deployment, Release}
  alias Homelab.Mocks.DockerClient
  alias Homelab.Observability.{StackRoles, Stacks}
  alias Homelab.{Repo, StackDaemon}
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  @gigabyte 1_073_741_824

  setup do
    stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, []} end)
    stub(Homelab.Mocks.Orchestrator, :restart, fn _id -> :ok end)
    StackDaemon.start()

    Req.Test.stub(StackDaemon, fn conn ->
      body =
        case conn.request_path do
          "/api/health" -> ~s({"version":"13.0.2"})
          "/metrics" -> ~s(vm_app_version{short_version="v1.56.0"} 1)
          _ -> ~s({"data":{"result":[]}})
        end

      Plug.Conn.resp(conn, 200, body)
    end)

    :ok
  end

  defp space!, do: insert(:tenant, name: "TraceLager", slug: "tracelager")

  defp app!(space, name, image, attrs \\ %{}) do
    template =
      insert(:app_template,
        slug: String.downcase(name),
        name: name,
        image: image,
        volumes: [],
        default_env: %{}
      )

    insert(
      :deployment,
      Map.merge(
        %{
          tenant: space,
          app_template: template,
          domain: nil,
          status: :running,
          external_id: "c-#{name}",
          volumes_override: []
        },
        Map.new(attrs)
      )
    )
  end

  defp volume(path, source),
    do: %{"container_path" => path, "type" => "volume", "source" => source}

  defp grafana!(space) do
    app!(space, "Graphs", "grafana/grafana:13.0.2",
      domain: "graphs.example.test",
      volumes_override: [volume("/var/lib/grafana", "gfdata")]
    )
  end

  defp metrics!(space) do
    app!(space, "Metrics", "victoriametrics/victoria-metrics:v1.151.0",
      volumes_override: [volume("/storage", "vmdata")]
    )
  end

  # The daemon with `vmdata` holding 2 GB.
  defp with_usage do
    answer = fn
      "/system/df", _ ->
        {:ok,
         %{
           "Volumes" => [
             %{"Name" => "vmdata", "UsageData" => %{"Size" => 2 * @gigabyte, "RefCount" => 1}}
           ]
         }}

      "/volumes/" <> _, _ ->
        {:ok, %{"Options" => nil}}

      path, _ ->
        StackDaemon.answer(path)
    end

    stub(DockerClient, :get, answer)
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=observability")
    _ = render_async(view)
    view
  end

  defp open_link(conn) do
    view = open(conn)
    view |> element("#observability-link") |> render_click()
    assert DaisyClasses.find(render(view)) == []
    view
  end

  defp click(view, selector), do: view |> element(selector) |> render_click()
  defp answer(view, attrs), do: view |> form("#link-stack-form", link: attrs) |> render_change()
  defp submit(view), do: view |> form("#link-stack-form") |> render_submit()
  defp member(stack, role), do: Enum.find(stack.members, &(&1.role == role))

  describe "without a stack" do
    test "linking is offered once a space has apps for it", %{conn: conn} do
      refute has_element?(open(conn), "#observability-link")
      metrics!(space!())
      assert has_element?(open(conn), "#observability-link")
    end

    test "an app that is gone by the time it is opened is said", %{conn: conn} do
      app = metrics!(space!())
      view = open(conn)
      Repo.delete!(app)

      assert click(view, "#observability-link") =~ "No space has apps to link any more."
      refute has_element?(view, "#link-stack-dialog")
      refute has_element?(view, "#observability-link")
    end
  end

  describe "the dialog" do
    setup do
      space = space!()
      %{space: space, metrics: metrics!(space), grafana: grafana!(space)}
    end

    test "has every role, with the apps there are kept and the rest added", context do
      %{conn: conn, metrics: metrics} = context
      view = open_link(conn)

      assert has_element?(view, "#link-stack-space option[selected]", "TraceLager")
      for role <- StackRoles.all(), do: assert(has_element?(view, "#link-role-#{role}"))

      assert has_element?(view, "#link-role-metrics-app option[selected][value='#{metrics.id}']")
      assert has_element?(view, "#link-role-metrics-keep[aria-pressed=true]")
      assert has_element?(view, "#link-role-metrics", "HIAB's metrics go to this one.")
      assert has_element?(view, "input#link-role-logs-app[type=checkbox][checked]")
      refute has_element?(view, "#link-role-logs-keep")

      # Nothing of HIAB's makes a Grafana, and it does make a VictoriaLogs.
      refute has_element?(view, "#link-stack-grafana")
      assert has_element?(view, "#link-stack-retention")
      assert has_element?(view, "#link-stack-submit:not([disabled])", "Link stack")

      click(view, "#link-stack-cancel")
      refute has_element?(view, "#link-stack-dialog")
    end

    test "leaving an app out says which others do not run without it", %{conn: conn} do
      view = open_link(conn)
      answer(view, %{logs_app: "none"})

      assert has_element?(
               view,
               "#link-role-log_collector-error",
               "vlagent does not run without VictoriaLogs."
             )

      assert has_element?(view, "#link-role-logs", "Left out of the stack.")
      assert has_element?(view, "#link-stack-submit[disabled]")

      answer(view, %{logs_app: "own"})
      refute has_element?(view, "#link-role-log_collector-error")
      assert has_element?(view, "#link-stack-submit:not([disabled])")
    end

    test "replacing is chosen per app or for all of them", %{conn: conn} do
      view = open_link(conn)

      click(view, "#link-role-metrics-replace")
      assert has_element?(view, "#link-role-metrics-replace[aria-pressed=true]")
      assert has_element?(view, "#link-role-dashboards-keep[aria-pressed=true]")
      assert has_element?(view, "#link-stack-submit", "Link and replace 1 app…")

      click(view, "#link-stack-replace-all")
      assert has_element?(view, "#link-stack-submit", "Link and replace 2 apps…")

      # HIAB's Grafana takes over the address of the one it replaces, and it stays that when
      # something else changes after.
      assert has_element?(view, "#link-stack-grafana[value='graphs.example.test']")
      click(view, "#link-role-metrics-keep")
      assert has_element?(view, "#link-stack-grafana[value='graphs.example.test']")
      assert has_element?(view, "#link-stack-submit", "Link and replace 1 app…")

      answer(view, %{dashboards_app: "own"})
      assert has_element?(view, "#link-role-dashboards-replace[disabled]")
      assert has_element?(view, "#link-stack-submit", "Link stack")
    end

    test "apps are chosen by name, and by slug when two have the same", context do
      %{conn: conn, space: space, metrics: metrics} = context
      named = "#link-role-metrics-app option[value='#{metrics.id}']"
      assert open_link(conn) |> element(named) |> render() =~ ">Metrics<"

      other = app!(space, "Metrics-2", "victoriametrics/victoria-metrics:v1.151.0")
      Repo.update!(Ecto.Changeset.change(other.app_template, name: "Metrics"))

      view = open_link(conn)
      assert view |> element(named) |> render() =~ ">metrics<"
      second = "#link-role-metrics-app option[value='#{other.id}']"
      assert view |> element(second) |> render() =~ ">metrics-2<"
    end

    test "another space has its own apps", %{conn: conn} do
      other = insert(:tenant, name: "Zed", slug: "zed")
      app!(other, "Logs", "victoriametrics/victoria-logs:v1.56.0")
      view = open_link(conn)

      answer(view, %{space: other.id})
      assert has_element?(view, "select#link-role-logs-app")
      assert has_element?(view, "input#link-role-metrics-app")
    end
  end

  describe "linking" do
    setup do
      space = space!()
      %{space: space, metrics: metrics!(space), grafana: grafana!(space)}
    end

    test "makes the stack and goes to its release", context do
      %{conn: conn, user: user, metrics: metrics, grafana: grafana} = context
      view = open_link(conn)
      assert submit(view) =~ "Linking…"

      {path, flash} = assert_redirect(view, 10_000)
      stack = Stacks.get()

      assert path == "/deployments/#{grafana.id}?tab=releases"
      assert flash["info"] =~ "Linking the stack in TraceLager"
      assert member(stack, :metrics).deployment_id == metrics.id
      assert stack.linked_by_id == user.id
    end

    test "that HIAB's apps refuse says why, and can be tried again", %{conn: conn} do
      Req.Test.stub(StackDaemon, &Plug.Conn.resp(&1, 404, ""))
      view = open_link(conn)
      submit(view)
      _ = render_async(view)

      assert has_element?(view, "#link-stack-error", "VictoriaMetrics answered 404.")
      assert has_element?(view, "#link-stack-submit:not([disabled])")
      assert Stacks.get() == nil
    end

    test "an answer that stopped being right stays in the form", context do
      %{conn: conn, metrics: metrics} = context
      view = open_link(conn)
      Repo.delete!(metrics)
      submit(view)
      _ = render_async(view)

      assert has_element?(view, "#link-role-metrics-error", "is not in this space any more")
      assert has_element?(view, "#link-stack-submit[disabled]")
    end

    test "cannot be closed or started twice", %{conn: conn} do
      test_pid = self()

      stub(DockerClient, :upload_archive, fn _, _, _ ->
        send(test_pid, {:writing, self()})

        receive do
          :go -> {:error, :enospc}
        end
      end)

      view = open_link(conn)
      submit(view)
      assert_receive {:writing, linker}, 5_000

      render_click(view, "close_stack_link")
      render_submit(view, "submit_stack_link", %{"link" => %{}})
      assert has_element?(view, "#link-stack-submit[disabled]", "Linking…")
      refute_received {:writing, _}

      stub(DockerClient, :upload_archive, fn _, _, _ -> :ok end)
      send(linker, :go)
      _ = render_async(view)
      assert has_element?(view, "#link-stack-error", ":enospc")
    end
  end

  describe "replacing" do
    setup do
      space = space!()
      %{space: space, metrics: metrics!(space), grafana: grafana!(space)}
    end

    test "says what is deleted first, and deletes it only when confirmed", context do
      %{conn: conn, metrics: metrics} = context
      with_usage()
      view = open_link(conn)
      click(view, "#link-role-metrics-replace")
      submit(view)
      _ = render_async(view)

      assert has_element?(view, "#replace-apps-dialog", "Replace 1 app in TraceLager?")
      assert has_element?(view, "#replace-volume-vmdata", "2.0 GB")
      assert has_element?(view, "#replace-volume-vmdata", "No backup")
      assert has_element?(view, "#replace-apps-lost", "2.0 GB has no backup")
      refute has_element?(view, "#replace-apps-backups")
      assert DaisyClasses.find(render(view)) == []
      assert Stacks.get() == nil

      click(view, "#replace-apps-cancel")
      refute has_element?(view, "#replace-apps-dialog")
      assert has_element?(view, "#link-role-metrics-replace[aria-pressed=true]")

      submit(view)
      _ = render_async(view)
      click(view, "#replace-apps-confirm")
      assert_redirect(view, 10_000)

      [release] = Repo.all(Release) |> Repo.preload(:steps)
      assert release.plan["kind"] == "replace"

      assert [metrics.id] ==
               for(
                 %{type: :remove_replaced_app} = s <- release.steps,
                 do: s.resource_handle["deployment_id"]
               )

      assert Repo.get(Deployment, metrics.id)
    end

    test "shows it is reading while the volumes are read", %{conn: conn} do
      test = self()

      stub(DockerClient, :get, fn
        "/volumes/" <> _, _ ->
          send(test, {:reading, self()})

          receive do
            :read -> {:ok, %{"Options" => nil}}
          end

        path, _ ->
          StackDaemon.answer(path)
      end)

      view = open_link(conn)
      click(view, "#link-role-metrics-replace")
      submit(view)
      assert_receive {:reading, reader}, 5_000

      assert has_element?(view, "#replace-apps-reading[role=status] .hl-spin")
      assert has_element?(view, "#replace-apps-confirm[disabled]")

      send(reader, :read)
      _ = render_async(view)

      refute has_element?(view, "#replace-apps-reading")
      assert has_element?(view, "#replace-volume-vmdata")
    end

    test "says what it knows of a backup, a folder and an address", context do
      %{conn: conn, metrics: metrics, grafana: grafana} = context

      insert(:backup_job,
        deployment: metrics,
        status: :completed,
        completed_at: ~U[2026-12-18 04:00:00Z],
        snapshot_id: "s1",
        manifest: backup_manifest(metrics)
      )

      stub(DockerClient, :get, fn
        "/system/df", _ -> {:error, :timeout}
        "/volumes/gfdata", _ -> {:ok, %{"Options" => %{"device" => "/tank/grafana"}}}
        "/volumes/" <> _, _ -> {:ok, %{"Options" => nil}}
        path, _ -> StackDaemon.answer(path)
      end)

      view = open_link(conn)
      click(view, "#link-stack-replace-all")

      view
      |> form("#link-stack-form", link: %{grafana_domain: "new.example.test"})
      |> render_submit()

      _ = render_async(view)

      assert has_element?(view, "#replace-volume-vmdata", "Size unknown")
      assert has_element?(view, "#replace-volume-vmdata", "Backed up")
      assert has_element?(view, "#replace-apps-backups")
      assert has_element?(view, "#replace-volume-gfdata", "/tank/grafana")
      refute has_element?(view, "#replace-volume-gfdata", "No backup")
      assert has_element?(view, "#replace-app-#{grafana.id}", "graphs.example.test")
      refute has_element?(view, "#replace-apps-lost", "can't be recovered")
    end

    test "is not possible while the daemon does not say what is lost", %{conn: conn} do
      stub(DockerClient, :get, fn
        "/volumes/" <> _, _ -> {:error, {:connection_error, :econnrefused}}
        path, _ -> StackDaemon.answer(path)
      end)

      view = open_link(conn)
      click(view, "#link-role-metrics-replace")
      submit(view)
      _ = render_async(view)

      assert has_element?(view, "#replace-apps-error", "Docker does not answer")
      assert has_element?(view, "#replace-apps-confirm[disabled]")
      render_click(view, "replace_stack_apps")
      assert Stacks.get() == nil
    end
  end

  describe "a stack that is there" do
    test "opens as it is, and changing nothing restarts nothing", %{conn: conn} do
      stack = StackDaemon.stack!()

      for m <- stack.members,
          do:
            Repo.update!(
              Ecto.Changeset.change(m.deployment, external_id: "c-#{m.id}", status: :running)
            )

      StackDaemon.sending(Stacks.endpoints(stack))
      :ok = Stacks.refresh_config()
      view = open(conn)

      assert has_element?(view, "#observability-space-row", "Installed")
      click(view, "#observability-change")
      assert has_element?(view, "#link-stack-dialog", "Change the stack")
      assert has_element?(view, "#link-stack-submit", "Change stack")

      submit(view)
      _ = render_async(view)

      refute has_element?(view, "#link-stack-dialog")
      assert Stacks.get().id != stack.id

      assert Enum.sort(Enum.map(Stacks.get().members, & &1.deployment_id)) ==
               Enum.sort(Enum.map(stack.members, & &1.deployment_id))

      path = StackDaemon.restart_path()
      refute_received {:posted, ^path}
    end

    test "an unlinked one is linked again, and HIAB restarts to send to it", %{conn: conn} do
      stack = StackDaemon.stack!()

      for m <- stack.members,
          do:
            Repo.update!(
              Ecto.Changeset.change(m.deployment, external_id: "c-#{m.id}", status: :running)
            )

      Repo.delete!(stack)
      view = open_link(conn)
      assert has_element?(view, "#link-role-metrics", "HIAB uses the one it made.")
      submit(view)

      path = StackDaemon.restart_path()
      assert_receive {:posted, ^path}, 10_000
      assert render(view) =~ "The stack in Observability is linked."
      assert length(Stacks.get().members) == 10
    end

    test "with an app somebody else set up is Linked, and has no password of HIAB's",
         %{conn: conn} do
      space = space!()
      grafana!(space)
      view = open_link(conn)
      assert has_element?(view, "#link-role-dashboards", "It restarts to load")
      submit(view)
      assert_redirect(view, 10_000)

      view = open(conn)
      click(view, "#observability-change")
      assert has_element?(view, "#link-role-dashboards", "It has HIAB's data sources")
      click(view, "#link-stack-cancel")
      assert has_element?(view, "#observability-space-row", "Linked")
      assert has_element?(view, "#observability-grafana-row", "graphs.example.test")
      refute has_element?(view, "#observability-grafana-password")
      assert has_element?(view, "#observability-member-dashboards", "Dashboards")
    end
  end
end
