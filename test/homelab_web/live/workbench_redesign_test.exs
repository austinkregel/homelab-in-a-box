defmodule HomelabWeb.WorkbenchRedesignTest do
  @moduledoc """
  The Workbench page on the design system: each state the page can be in (fresh, with
  workspace files, building, build failed, built, running, no networks) renders its
  elements, and no render carries a daisyUI class.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:tenant)

    prev = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    on_exit(fn -> Application.put_env(:homelab, :docker_client, prev) end)

    workbench = Application.get_env(:homelab, :workbench)

    root =
      Path.join(
        System.tmp_dir!(),
        "workbench-redesign-test-#{System.unique_integer([:positive])}"
      )

    Application.put_env(:homelab, :workbench, Keyword.put(workbench, :root, root))

    on_exit(fn ->
      Application.put_env(:homelab, :workbench, workbench)
      File.rm_rf(root)
    end)

    :ok
  end

  defp no_daisy!(html) do
    assert DaisyClasses.find(html) == []
    html
  end

  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  # Makes the next build report to the test and hold until it is released, so the test can
  # look at the page while the build runs and then wait for the build task to finish.
  defp stub_held_build(result) do
    test_pid = self()

    stub(Homelab.Mocks.DockerClient, :build, fn _query, _context, on_event ->
      on_event.(%{"stream" => "Step 1/1 : FROM alpine:latest\n"})
      send(test_pid, {:build_started, self()})

      receive do
        :release -> result
      end
    end)
  end

  defp start_build(view, name \\ "Notes API") do
    view
    |> form("#build-form", %{"name" => name, "tag" => "0.3"})
    |> render_submit()

    assert_receive {:build_started, task_pid}
    task_pid
  end

  defp finish_build(view, task_pid) do
    ref = Process.monitor(task_pid)
    send(task_pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^task_pid, _reason}
    render(view)
  end

  defp stub_docker_resources(networks) do
    Homelab.Mocks.Orchestrator
    |> stub(:list_volumes, fn -> {:ok, [%{name: "notes-data", driver: "local", labels: %{}}]} end)
    |> stub(:list_networks, fn -> {:ok, networks} end)
  end

  defp built_view(conn, networks \\ [%{name: "homelab-proxy", driver: "bridge", labels: %{}}]) do
    stub_held_build(:ok)
    stub_docker_resources(networks)

    {:ok, view, _html} = live(conn, ~p"/workbench")
    task_pid = start_build(view)
    finish_build(view, task_pid)
    view
  end

  describe "a fresh page" do
    test "shows the header facts, the editor, the build form and an empty workspace", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, ~p"/workbench")
      no_daisy!(html)

      assert has_element?(view, "#workbench-header h1", "Workbench")
      assert text(view, "#workbench-header") =~ "1 build file"
      assert text(view, "#workbench-header") =~ "0 workspace files"

      assert has_element?(view, "#build-file-tabs #build-file-tab-0[aria-selected=true]")
      refute has_element?(view, "#build-file-remove-0")
      assert has_element?(view, "#build-file-name[disabled]")
      assert has_element?(view, "#build-file-content")

      assert has_element?(view, "#upload-form #upload-button")
      assert has_element?(view, "#workspace-quota [role=progressbar][aria-valuenow='0']")
      assert text(view, "#workspace-usage") == "0 B of 1.0 GB"
      assert has_element?(view, "#workspace-empty")
      refute has_element?(view, "#workspace-files")

      assert has_element?(view, "#build-form #build-name")
      assert has_element?(view, "#build-form #build-tag")
      assert has_element?(view, "#build-submit:not([disabled])")

      refute has_element?(view, "#build-log")
      refute has_element?(view, "#build-result")
      refute has_element?(view, "#quick-run")
    end
  end

  describe "build files" do
    test "an added file gets its own tab and remove button, and the header counts it", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/workbench")

      view |> element("#add-build-file") |> render_click() |> no_daisy!()

      assert has_element?(view, "#build-file-tab-1[aria-selected=true]")
      assert has_element?(view, "#build-file-tab-0[aria-selected=false]")
      assert has_element?(view, "#build-file-remove-1")
      assert has_element?(view, "#build-file-name:not([disabled])")
      assert text(view, "#workbench-header") =~ "2 build files"

      view |> element("#build-file-tab-0") |> render_click() |> no_daisy!()
      assert has_element?(view, "#build-file-tab-0[aria-selected=true]")

      view |> element("#build-file-remove-1") |> render_click() |> no_daisy!()
      refute has_element?(view, "#build-file-tab-1")
      assert text(view, "#workbench-header") =~ "1 build file"
    end
  end

  describe "workspace files" do
    test "an upload is listed in the table well, counted, and can be removed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/workbench")

      upload =
        file_input(view, "#upload-form", :context_files, [
          %{name: "app.py", content: "print('hi')", type: "text/plain"}
        ])

      upload |> render_upload("app.py") |> no_daisy!()

      assert has_element?(view, "#workspace-files #workspace-file-0", "app.py")
      refute has_element?(view, "#workspace-empty")
      assert text(view, "#workbench-header") =~ "1 workspace file"
      assert text(view, "#workspace-usage") == "11 B of 1.0 GB"

      view
      |> element("#workspace-file-0 button[phx-click=delete_workspace_file]")
      |> render_click()
      |> no_daisy!()

      refute has_element?(view, "#workspace-files")
      assert has_element?(view, "#workspace-empty")
    end

    test "choosing more files than the upload takes says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/workbench")

      files = for i <- 1..21, do: %{name: "f#{i}.txt", content: "x", type: "text/plain"}
      upload = file_input(view, "#upload-form", :context_files, files)

      _ = preflight_upload(upload)
      render(view) |> no_daisy!()

      assert has_element?(view, "#upload-error-too_many_files")
    end
  end

  describe "building" do
    test "while the build runs the button is disabled and the log shows its output", %{
      conn: conn
    } do
      stub_held_build(:ok)
      stub_docker_resources([])

      {:ok, view, _html} = live(conn, ~p"/workbench")
      task_pid = start_build(view)

      html = render(view) |> no_daisy!()
      assert has_element?(view, "#build-submit[disabled]")
      assert has_element?(view, "#build-submit .hl-spin")
      assert has_element?(view, "#build-log")
      refute has_element?(view, "#build-error")
      assert html =~ "Building..."

      finish_build(view, task_pid) |> no_daisy!()
      assert has_element?(view, "#build-submit:not([disabled])")
      assert text(view, "#build-log") =~ "Step 1/1 : FROM alpine:latest"
    end

    test "a failed build shows its error under the log and no result", %{conn: conn} do
      stub_held_build({:error, {:build_failed, "pull access denied for nope"}})

      {:ok, view, _html} = live(conn, ~p"/workbench")
      task_pid = start_build(view)
      finish_build(view, task_pid) |> no_daisy!()

      assert text(view, "#build-log #build-error") == "pull access denied for nope"
      assert has_element?(view, "#build-submit:not([disabled])")
      refute has_element?(view, "#build-result")
      refute has_element?(view, "#quick-run")
    end
  end

  describe "a built image" do
    test "shows the image with Configure & deploy and the quick run card", %{conn: conn} do
      view = built_view(conn)
      no_daisy!(render(view))

      assert text(view, "#build-result #built-image") == "homelab-built/notes-api:0.3"
      assert has_element?(view, "#build-result-help")

      template =
        Homelab.Repo.get_by!(Homelab.Catalog.AppTemplate, image: "homelab-built/notes-api:0.3")

      assert has_element?(view, ~s(#configure-deploy[href="/catalog?template=#{template.id}"]))

      assert has_element?(view, "#quick-run #quick-run-heading")
      assert has_element?(view, "#run-submit[form=run-form][type=submit]")
      refute has_element?(view, "#stop-run")
      refute has_element?(view, "#run-status")
      assert has_element?(view, "#run-networks input[name='networks[]'][value=homelab-proxy]")
      refute has_element?(view, "#run-networks-empty")
      refute has_element?(view, "#run-log-viewer")
    end

    test "volume and variable rows are added and removed", %{conn: conn} do
      view = built_view(conn)

      view |> element("#add-run-volume") |> render_click() |> no_daisy!()

      assert has_element?(
               view,
               "#run-volume-0 select[name='volumes[0][source]'] option",
               "notes-data"
             )

      assert has_element?(view, "#run-volume-0 input[name='volumes[0][container_path]']")

      view |> element("#add-run-env") |> render_click() |> no_daisy!()
      assert has_element?(view, "#run-env-0 input[name='env[0][key]']")
      assert has_element?(view, "#run-env-0 input[name='env[0][value]']")

      view |> element("#run-volume-0 button[phx-click=remove_run_volume]") |> render_click()
      refute has_element?(view, "#run-volume-0")

      view |> element("#run-env-0 button[phx-click=remove_run_env]") |> render_click()
      refute has_element?(view, "#run-env-0")
    end

    test "with no networks the card says so", %{conn: conn} do
      view = built_view(conn, [])
      no_daisy!(render(view))

      assert has_element?(view, "#run-networks-empty")
    end
  end

  describe "a quick run" do
    setup %{conn: conn} do
      view = built_view(conn)

      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:ok, "run-abc123"} end)
      |> stub(:get_service, fn _id ->
        {:ok,
         %{id: "run-abc123", name: "x", state: :running, replicas: 1, image: "i", labels: %{}}}
      end)
      |> stub(:logs, fn _id, _opts ->
        {:ok, [%Homelab.Docker.LogLine{stream: :stdout, text: "INFO: started"}]}
      end)
      |> stub(:undeploy, fn _id -> :ok end)

      %{view: view}
    end

    test "starts pending, shows running with its log, and stops back to Run here", %{view: view} do
      view
      |> element("#run-form")
      |> render_submit(%{"networks" => ["homelab-proxy"]})
      |> no_daisy!()

      assert has_element?(view, "#stop-run.hl-btn.hl-btn-secondary")
      refute has_element?(view, "#run-submit")
      assert has_element?(view, "#run-status.hl-warning", "pending")
      assert has_element?(view, "#run-log-viewer")

      send(view.pid, :poll_run)
      render(view) |> no_daisy!()

      assert has_element?(view, "#run-status.hl-success", "running")
      assert text(view, "#run-log-viewer") == "INFO: started"

      view |> element("#stop-run") |> render_click() |> no_daisy!()

      assert has_element?(view, "#run-submit")
      refute has_element?(view, "#stop-run")
      refute has_element?(view, "#run-status")
      refute has_element?(view, "#run-log-viewer")
    end
  end
end
