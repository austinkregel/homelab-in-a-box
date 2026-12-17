defmodule HomelabWeb.WorkbenchImageOriginTest do
  @moduledoc """
  A Workbench build knows where its image lives the moment it finishes: on this host
  only, or pushed to the self-hosted registry. The template records that, so a failed
  pull of a pushed build later fails the deploy instead of running the host's copy.
  """

  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Catalog.AppTemplate

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    # The app routes nowhere until a space exists.
    insert(:tenant)

    prev = %{
      docker_client: Application.get_env(:homelab, :docker_client),
      workbench: Application.get_env(:homelab, :workbench),
      registry_enabled: Application.get_env(:homelab, :registry_enabled),
      registry_credentials: Application.get_env(:homelab, :registry_credentials)
    }

    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

    root =
      Path.join(System.tmp_dir!(), "workbench-origin-test-#{System.unique_integer([:positive])}")

    Application.put_env(:homelab, :workbench, Keyword.put(prev.workbench, :root, root))
    Application.put_env(:homelab, :registry_enabled, false)

    on_exit(fn ->
      Enum.each(prev, fn
        {key, nil} -> Application.delete_env(:homelab, key)
        {key, value} -> Application.put_env(:homelab, key, value)
      end)

      File.rm_rf(root)
    end)

    test_pid = self()

    # The build runs in a Task the page starts; reporting its pid is what lets the test
    # wait for it to finish without sleeping.
    stub(Homelab.Mocks.DockerClient, :build, fn _query, _context, _on_event ->
      send(test_pid, {:build_task, self()})
      :ok
    end)

    Homelab.Mocks.Orchestrator
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:list_networks, fn -> {:ok, []} end)

    :ok
  end

  # Submits a build and returns once the page has handled its result: the task has
  # exited (so its result is already in the page's mailbox) and the page has processed
  # everything queued before this call.
  defp build_image(conn, name) do
    {:ok, view, _html} = live(conn, ~p"/workbench")

    view
    |> form("form[phx-submit=build_image]", %{"name" => name, "tag" => "v1"})
    |> render_submit()

    assert_receive {:build_task, task}
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _}
    _ = :sys.get_state(view.pid)

    view
  end

  defp template!(source_id), do: Homelab.Repo.get_by!(AppTemplate, source_id: source_id)

  test "an image that stays on this host is recorded as host-only", %{conn: conn} do
    _view = build_image(conn, "Local Tool")

    assert template!("homelab-built/local-tool:v1").image_origin == :host_only
  end

  test "an image pushed to the self-hosted registry is recorded as :registry", %{conn: conn} do
    Application.put_env(:homelab, :registry_enabled, true)
    Application.put_env(:homelab, :registry_credentials, {"bob", "s3cret"})

    stub(Homelab.Mocks.DockerClient, :post, fn _path, _body, _opts -> {:ok, %{}} end)
    stub(Homelab.Mocks.DockerClient, :push, fn _image, _opts -> :ok end)

    _view = build_image(conn, "Pushed Tool")

    pushed = "#{Homelab.Config.registry_ref_prefix()}/homelab-built/pushed-tool:v1"
    assert template!(pushed).image_origin == :registry
  end
end
