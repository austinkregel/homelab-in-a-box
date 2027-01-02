defmodule HomelabWeb.SettingsImportAbandonTest do
  # The Abandon control on Settings › Import, beside an earlier import whose release is
  # still active: whether a runner holds that release's lease, until when, and what
  # abandoning it does in each case.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{Release, Releases}
  alias Homelab.Repo
  alias Homelab.Settings
  alias HomelabWeb.DaisyClasses

  import Ecto.Query

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    prev_client = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :adoption_root, "/srv/appdata")
    Settings.evict("adoption_root")

    on_exit(fn ->
      if prev_client,
        do: Application.put_env(:homelab, :docker_client, prev_client),
        else: Application.delete_env(:homelab, :docker_client)

      Settings.evict("adoption_root")
      Application.delete_env(:homelab, :adoption_root)
    end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts ->
        {:ok, []}

      "/containers/json?all=true", _opts ->
        {:ok, [%{"Id" => "abc123"}]}

      "/containers/abc123/json", _opts ->
        {:ok,
         %{
           "Id" => "abc123",
           "Name" => "/homelab-postgres",
           "Config" => %{"Image" => "postgres:16.2", "User" => "999:999"},
           "HostConfig" => %{"RestartPolicy" => %{"Name" => "always"}},
           "State" => %{"Status" => "running"},
           "Mounts" => [
             %{
               "Type" => "bind",
               "Source" => "/srv/appdata/pg",
               "Destination" => "/var/lib/postgresql/data",
               "RW" => true
             }
           ]
         }}
    end)

    space = insert(:tenant, name: "Home Lab")

    template =
      insert(:app_template,
        slug: "adopted-homelab-postgres",
        name: "homelab-postgres",
        source: "adopted",
        source_id: "homelab-postgres"
      )

    {:ok, deployment} =
      Homelab.Deployments.create_deployment(%{
        tenant_id: space.id,
        app_template_id: template.id,
        status: :pending
      })

    {:ok, release} = Releases.plan_release(deployment, [%{type: :app_container}])
    {:ok, release} = Releases.transition_release(release, :provisioning, [:planning])

    %{deployment: deployment, release: release}
  end

  defp lease(release, holder, seconds_from_now) do
    expires =
      DateTime.utc_now() |> DateTime.add(seconds_from_now, :second) |> DateTime.truncate(:second)

    {1, _} =
      Release
      |> where([r], r.id == ^release.id)
      |> Repo.update_all(set: [lease_owner: holder, lease_expires_at: expires])

    expires
  end

  defp open_discovered(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=import")
    view |> element("#import-discover") |> render_click()
    view
  end

  defp confirm_text(view, selector) do
    [text] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-confirm")

    text
  end

  defp assert_clean(view) do
    html = view |> element("[id^='settings-section-']") |> render()
    assert DaisyClasses.find(html) == [], "daisyUI: #{inspect(DaisyClasses.find(html))}"
  end

  test "a release a live runner holds names the runner and its lease expiry, and says the work in flight finishes first",
       %{conn: conn, release: release} do
    expires = lease(release, "oban-job-42", 90)
    view = open_discovered(conn)

    lease_line = "#import-abandon-lease-#{release.id}"
    assert has_element?(view, lease_line, "oban-job-42")
    assert has_element?(view, lease_line, Calendar.strftime(expires, "%H:%M:%S"))

    effect = "#import-abandon-effect-#{release.id}"
    assert has_element?(view, effect, "finishes first, then nothing else runs")
    assert has_element?(view, effect, "a retry waits for it")

    confirm = confirm_text(view, "#import-abandon-#{release.id}")
    assert confirm =~ "oban-job-42 holds its lease"
    assert confirm =~ "then nothing else runs"
    assert confirm =~ "no container is stopped, started or removed"
    assert_clean(view)

    view |> element("#import-abandon-#{release.id}") |> render_click()

    abandoned = Releases.get_release(release.id)
    assert abandoned.status == :failed
    assert abandoned.lease_owner == "oban-job-42"
    assert has_element?(view, "#flash-info", "oban-job-42")
    assert has_element?(view, "#flash-info", "then nothing else runs")
    refute has_element?(view, "#import-abandon-#{release.id}")
  end

  test "a release whose lease ran out names the runner that held it and when it ran out",
       %{conn: conn, release: release} do
    expired = lease(release, "oban-job-7", -300)
    view = open_discovered(conn)

    lease_line = "#import-abandon-lease-#{release.id}"
    assert has_element?(view, lease_line, "No runner holds its lease")
    assert has_element?(view, lease_line, "oban-job-7")
    assert has_element?(view, lease_line, Calendar.strftime(expired, "%H:%M:%S"))

    effect = "#import-abandon-effect-#{release.id}"
    assert has_element?(view, effect, "It stops nothing and deletes nothing")
    refute has_element?(view, effect, "finishes first")
    refute confirm_text(view, "#import-abandon-#{release.id}") =~ "Still running"
    assert_clean(view)

    view |> element("#import-abandon-#{release.id}") |> render_click()

    abandoned = Releases.get_release(release.id)
    assert abandoned.status == :failed
    assert abandoned.lease_owner == nil
    assert has_element?(view, "#flash-info", "Nothing on the host was touched")
  end

  test "a release no runner has taken says so", %{conn: conn, release: release} do
    view = open_discovered(conn)

    assert has_element?(view, "#import-abandon-lease-#{release.id}", "No runner holds its lease")

    assert has_element?(
             view,
             "#import-abandon-effect-#{release.id}",
             "It stops nothing and deletes nothing"
           )

    refute confirm_text(view, "#import-abandon-#{release.id}") =~ "Still running"
    assert_clean(view)
  end

  test "a move onto the app's own network says its previous container is put back", ctx do
    %{conn: conn, deployment: deployment, release: release} = ctx
    Repo.delete!(release)

    {:ok, move} =
      Releases.plan_release(deployment, [%{type: :app_container}],
        plan: %{"kind" => Deployments.route_move_kind()}
      )

    view = open_discovered(conn)

    assert has_element?(
             view,
             "#import-abandon-effect-#{move.id}",
             "puts the app's previous container back"
           )

    confirm = confirm_text(view, "#import-abandon-#{move.id}")
    assert confirm =~ "puts the app's previous container back"
    refute confirm =~ "no container is stopped, started or removed"
    assert_clean(view)

    view |> element("#import-abandon-#{move.id}") |> render_click()

    assert %{status: :rolling_back} = Releases.get_release(move.id)
    assert has_element?(view, "#flash-info", "previous container is put back")

    # The page still offers it until the runner is done; asking again changes nothing.
    render_click(view, "abandon_release", %{"id" => to_string(move.id)})
    assert has_element?(view, "#flash-error", "already being undone")
  end
end
