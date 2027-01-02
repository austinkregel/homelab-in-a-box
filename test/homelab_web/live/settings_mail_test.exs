defmodule HomelabWeb.SettingsMailTest do
  @moduledoc "Settings › Mail, in each state the mail server can be in."
  use HomelabWeb.ConnCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.{Backups, Deployments, FakeDns, MailDaemon, Repo, StackDaemon, Stalwart}
  alias Homelab.Deployments.Releases
  alias Homelab.Mocks.{DockerClient, Orchestrator}
  alias Homelab.Stalwart.{Password, Records, Roles, Server}
  alias HomelabWeb.DaisyClasses

  @host "mail.example.test"
  @accounts ["inbox@example.test", "admin@example.test", "sam@example.test"]

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Orchestrator, :list_services, fn -> {:ok, []} end)
    StackDaemon.put_env(:docker_client, DockerClient)
    daemon = MailDaemon.start()
    %{daemon: daemon, dns: MailDaemon.ready_for_mail!("example.test")}
  end

  # A mail server whose install is done: its certificate is there, its records published.
  defp installed!(context, inbox \\ "inbox") do
    deployment = installing!(inbox)
    expires = DateTime.utc_now() |> DateTime.add(80, :day) |> DateTime.truncate(:second)

    Server.set_up!(Stalwart.server(), "API_key")

    Stalwart.server()
    |> Server.certificate_changeset(%{certificate_name: @host, certificate_expires_at: expires})
    |> Repo.update!()

    assert Records.publish(Stalwart.server()) == :ok

    MailDaemon.answer_cli(context.daemon, fn
      ["query", "Domain" | _], _ ->
        {0, Jason.encode!(%{name: "example.test", catchAllAddress: "inbox@example.test"})}

      ["query", "Account" | _], _ ->
        {0, Enum.map_join(@accounts, "\r\n", &Jason.encode!(%{emailAddress: &1}))}

      ["apply" | _], _ ->
        {0, ""}
    end)

    deployment
  end

  defp installing!(inbox \\ "inbox") do
    deployment =
      insert(:deployment,
        tenant: insert(:tenant, slug: "mail", name: "Mail"),
        app_template: insert(:app_template, Roles.template(:server)),
        domain: @host,
        external_id: "stalwart"
      )

    {:ok, :ok} =
      Repo.transaction(fn ->
        Roles.created!(%{server: deployment}, %{domain: "example.test", inbox: inbox})
      end)

    deployment
  end

  defp release!(deployment, status) do
    {:ok, release} = Releases.plan_release(deployment, [])
    release |> Ecto.Changeset.change(status: status) |> Repo.update!()
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=mail")
    _ = render_async(view)
    assert DaisyClasses.find(render(view)) == []
    view
  end

  test "without one, offers to install it", %{conn: conn} do
    view = open(conn)
    assert has_element?(view, "#settings-nav-mail[aria-current=page]")
    assert has_element?(view, "#mail-install[href='/catalog?install=stalwart']")
    refute has_element?(view, "#mail-server")
    refute has_element?(view, "#settings-form")
  end

  test "while it is being installed, links to the release", %{conn: conn} do
    deployment = installing!()
    release!(deployment, :provisioning)
    view = open(conn)
    assert has_element?(view, "#mail-installing")
    assert has_element?(view, "#mail-release[href='/deployments/#{deployment.id}?tab=releases']")
    refute has_element?(view, "#mail-server")
    refute has_element?(view, "#mail-remove")

    # The page notices by itself when the install is done.
    Stalwart.server()
    |> Server.certificate_changeset(%{certificate_expires_at: DateTime.utc_now()})
    |> Repo.update!()

    send(view.pid, :mail_tick)
    _ = render_async(view)
    assert has_element?(view, "#mail-server")
  end

  test "an install that failed and could not be undone says so, and can be removed",
       %{conn: conn, daemon: daemon} do
    deployment = installing!()

    deployment
    |> release!(:rollback_failed)
    |> Ecto.Changeset.change(error_message: "volume is in use")
    |> Repo.update!()

    left = MailDaemon.leave(daemon, "mail-setup")
    stub(Orchestrator, :undeploy, fn "stalwart" -> :ok end)

    view = open(conn)
    refute has_element?(view, "#mail-installing")
    assert has_element?(view, "#mail-not-installed", "volume is in use")
    assert has_element?(view, "#mail-release[href='/deployments/#{deployment.id}?tab=releases']")

    remove(view)
    assert has_element?(view, "#mail-empty")
    assert {:removed, left} in MailDaemon.calls(daemon)
  end

  test "shows how it is and what to enter in an app", %{conn: conn} = context do
    deployment = installed!(context)
    view = open(conn)

    assert has_element?(view, "#mail-server-row [aria-label=Running]")
    assert has_element?(view, "#mail-server-row", "Stalwart 1.3.1")
    assert has_element?(view, "#mail-server-row", "Checked 0 s ago")
    assert has_element?(view, "#mail-web-admin[href='https://#{@host}/admin/']")
    assert has_element?(view, "#mail-certificate-row [aria-label=Valid]")
    assert has_element?(view, "#mail-records-row", "6 of 6 in UniFi Network.")
    assert has_element?(view, "#mail-backup-row", "None yet")

    assert has_element?(
             view,
             "#mail-backups[href='/deployments/#{deployment.id}?tab=backups']"
           )

    for {id, value} <- [
          {"mail-imap", "#{@host}:993"},
          {"mail-smtp", "#{@host}:465"},
          {"mail-dav", "https://#{@host}"}
        ],
        do: assert(has_element?(view, "##{id} button[data-copy-text='#{value}']"))

    assert has_element?(view, "#mail-record-imaps._tcp" |> escape(), "#{@host}:993")
  end

  defp escape(selector), do: String.replace(selector, ".", "\\.")

  test "a missing record is named, and published again", %{conn: conn, dns: dns} = context do
    installed!(context)
    FakeDns.drop(dns, "SRV", "_imaps._tcp.example.test")
    view = open(conn)

    assert has_element?(view, "#mail-records-row [aria-label='One missing']")
    assert has_element?(view, "#mail-records-row", "The one for incoming mail is missing.")
    assert has_element?(view, "#mail-records-table tr", "Missing")

    view |> element("#mail-publish") |> render_click()
    # The publishing, and then the look at what is there that it starts when it ends.
    for _task <- 1..2, do: render_async(view)
    assert has_element?(view, "#mail-records-row", "6 of 6 in UniFi Network.")
    assert length(FakeDns.records(dns)) == 6
  end

  test "none are published for an app that was removed behind the page", context do
    deployment = installed!(context)
    view = open(context.conn)
    {:ok, _} = deployment |> Ecto.Changeset.change(external_id: nil) |> Repo.update()
    {:ok, _} = deployment.id |> Deployments.get_deployment!() |> Deployments.destroy_deployment()

    view |> element("#mail-publish") |> render_click()
    _ = render_async(view)
    assert render(view) =~ "Stalwart was removed, so its DNS records were not published."
    assert FakeDns.records(context.dns) == []
  end

  test "none are published while a release of the app runs, which may be undoing itself",
       context do
    deployment = installed!(context)

    for %{name: name, type: type} <- FakeDns.records(context.dns),
        do: FakeDns.drop(context.dns, type, name)

    release!(deployment, :rolling_back)

    view = open(context.conn)

    view |> element("#mail-publish") |> render_click()
    _ = render_async(view)
    assert render(view) =~ "A release of Stalwart is running. Publish them when it is done."
    assert FakeDns.records(context.dns) == []
  end

  test "two missing ones are both named", %{conn: conn, dns: dns} = context do
    installed!(context)
    for name <- ~w(_caldavs _carddavs), do: FakeDns.drop(dns, "SRV", "#{name}._tcp.example.test")

    assert has_element?(
             open(conn),
             "#mail-records-row",
             "4 of 6 in UniFi Network. The ones for calendars and contacts are missing."
           )
  end

  test "says so when the provider or Docker does not answer", %{conn: conn} = context do
    installed!(context)
    reason = {:api_error, 401, "expired"}
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _ -> {:error, reason} end)

    stub(DockerClient, :get, fn
      "/containers/stalwart/json", _ -> {:error, {:connection_error, :econnrefused}}
      path, _ -> {:error, {:not_found, path}}
    end)

    view = open(conn)
    assert has_element?(view, "#mail-server-row", "Docker did not answer")
    assert has_element?(view, "#mail-records-error", "Its DNS records were not read.")
    assert has_element?(view, "#mail-records-table tr", "Unknown")
    assert has_element?(view, "#mail-accounts-error")
  end

  test "a renewal that failed is on the page", %{conn: conn} = context do
    installed!(context)

    Stalwart.server()
    |> Server.certificate_changeset(%{certificate_error: "Traefik has none."})
    |> Repo.update!()

    view = open(conn)
    assert has_element?(view, "#mail-certificate-error", "Traefik has none.")
    assert has_element?(view, "#mail-certificate-row [aria-label='Not renewed']")
  end

  test "that the apps can be blocked together is on the page", %{conn: conn} = context do
    installed!(context)
    refute has_element?(open(conn), "#mail-exemption-error")

    Stalwart.server()
    |> Ecto.Changeset.change(exemption_error: "Stalwart refused its settings: Unauthorized")
    |> Repo.update!()

    assert has_element?(open(conn), "#mail-exemption-error", "Unauthorized")
  end

  test "a new address that no release has reached is said, with the certificate it has",
       %{conn: conn} = context do
    deployment = installed!(context)
    refute has_element?(open(conn), "#mail-certificate-other")

    deployment |> Ecto.Changeset.change(domain: "post.example.test") |> Repo.update!()
    view = open(conn)
    assert has_element?(view, "#mail-certificate-row", "For #{@host} only")
    assert has_element?(view, "#mail-certificate-row [aria-label='For another address']")
    assert has_element?(view, "#mail-certificate-other", "its address is post.example.test")
    assert has_element?(view, "#mail-open-app[href='/deployments/#{deployment.id}']")
    assert has_element?(view, "#mail-records-row [aria-label='All missing']")

    # The release that brings it the right one runs.
    release!(deployment, :provisioning)
    view = open(conn)
    refute has_element?(view, "#mail-certificate-other")
    assert has_element?(view, "#mail-certificate-row [aria-label='For another address']")
  end

  test "an address it cannot have is refused on its own page, with the reason",
       %{conn: conn} = context do
    deployment = installed!(context)
    FakeDns.add(context.dns, %{type: "A", name: "nas.example.test", value: "192.0.2.9"})

    stub(Orchestrator, :stats, fn _id -> {:error, :not_found} end)
    stub(Orchestrator, :logs, fn _id, _opts -> {:ok, []} end)
    stub(Orchestrator, :get_service, fn _id -> {:error, :not_found} end)

    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=settings")
    routes = %{"0" => %{"host" => "nas.example.test", "port" => "8080"}}
    render_submit(view, "save_settings", %{"settings" => %{"routes" => routes}})
    assert render(view) =~ "A nas.example.test → 192.0.2.9"
    assert Deployments.get_deployment!(deployment.id).domain == @host
  end

  test "the last backup and the daily one", %{conn: conn} = context do
    deployment = installed!(context)
    at = ~U[2026-12-30 03:02:00Z]

    insert(:backup_job,
      deployment: deployment,
      status: :completed,
      started_at: at,
      completed_at: at
    )

    view = open(conn)
    assert has_element?(view, "#mail-backup-row [aria-label='Backed up']")
    assert has_element?(view, "#mail-backup-row #mail-backup-last", "Dec 30, 03:02")
    assert has_element?(view, "#mail-backup-row #mail-backup-daily", "03:00")

    {:ok, _} = Backups.put_schedule(deployment.id, %{enabled: false})
    view = open(conn)
    assert has_element?(view, "#mail-backup-row [aria-label=Off]", "")
    assert has_element?(view, "#mail-backup-row", "The daily backup is off")
  end

  test "a password is in the page only while it is shown", %{conn: conn} = context do
    deployment = installed!(context)
    {:ok, password} = Password.fetch(deployment.id, "admin")
    view = open(conn)

    refute render(view) =~ password
    assert has_element?(view, "#mail-password-admin[type=password]")

    view |> element("#mail-password-admin-show") |> render_click()
    assert has_element?(view, "#mail-password-admin[type=text][value='#{password}']")
    assert has_element?(view, "#mail-password-inbox[type=password]")

    view |> element("#mail-password-admin-show", "Hide") |> render_click()
    refute render(view) =~ password
  end

  test "the password of an inbox named in digits is shown too", %{conn: conn} = context do
    deployment = installed!(context, "2024")
    {:ok, password} = Password.fetch(deployment.id, "2024")
    view = open(conn)

    view |> element("#mail-password-2024-show") |> render_click()
    assert has_element?(view, "#mail-password-2024[type=text][value='#{password}']")
  end

  test "closing the page leaves no container that has the password", %{conn: conn} = context do
    installed!(context)
    test = self()

    MailDaemon.answer_cli(context.daemon, fn _, _ ->
      send(test, {:asked, self()})
      receive do: (:answer -> {0, ""})
    end)

    {:ok, view, _html} = live(conn, ~p"/settings?section=mail")
    assert_receive {:asked, asking}
    asked = Process.monitor(asking)
    Process.flag(:trap_exit, true)
    GenServer.stop(view.pid, {:shutdown, :closed})

    for _query <- 1..2, do: send(asking, :answer)
    assert_receive {:DOWN, ^asked, :process, ^asking, :normal}
    assert MailDaemon.left(context.daemon) == []
  end

  describe "the catch-all inbox" do
    defp choose(view, address),
      do: view |> form("#settings-form", mail: %{catch_all: address}) |> render_change()

    test "is saved through the save bar", %{conn: conn} = context do
      installed!(context)
      view = open(conn)

      assert has_element?(view, "#mail-catch-all option[selected]", "inbox@example.test")
      refute has_element?(view, "#mail-catch-all option", "admin@example.test")
      refute has_element?(view, "#settings-savebar")

      choose(view, "sam@example.test")
      assert has_element?(view, "#settings-savebar", "Catch-all inbox")

      view |> form("#settings-form", mail: %{catch_all: "sam@example.test"}) |> render_submit()
      assert render(view) =~ "sam@example.test gets the mail that no other account does."
      refute has_element?(view, "#settings-savebar")
      assert has_element?(view, "#mail-catch-all option[selected]", "sam@example.test")

      assert {["apply" | _], plan} = List.last(MailDaemon.cli_runs(context.daemon))

      assert %{"object" => "Domain", "value" => %{"domain" => domain}} = Jason.decode!(plan)
      assert domain == %{"name" => "example.test", "catchAllAddress" => "sam@example.test"}
    end

    test "stays in the form when Stalwart refuses it", %{conn: conn} = context do
      installed!(context)
      view = open(conn)
      MailDaemon.answer_cli(context.daemon, fn _, _ -> {1, "error: Unauthorized"} end)

      choose(view, "sam@example.test")
      view |> form("#settings-form", mail: %{catch_all: "sam@example.test"}) |> render_submit()

      assert render(view) =~ "Nothing was changed. Stalwart refused its settings"
      assert has_element?(view, "#settings-savebar", "Catch-all inbox")
    end
  end

  describe "removing it" do
    setup do
      stub(Orchestrator, :undeploy, fn "stalwart" -> :ok end)
      :ok
    end

    defp remove(view) do
      view |> element("#mail-remove") |> render_click()
      view |> element("#remove-mail-confirm") |> render_click()
      _ = render_async(view)
      view
    end

    test "asks first, then deletes the records and the app", %{conn: conn, dns: dns} = context do
      installed!(context)
      view = open(conn)

      view |> element("#mail-remove") |> render_click()
      assert has_element?(view, "#remove-mail-dialog")
      view |> element("#remove-mail-cancel") |> render_click()
      refute has_element?(view, "#remove-mail-dialog")
      assert Stalwart.server()

      remove(view)
      assert has_element?(view, "#mail-empty")
      assert Deployments.list_deployments() == []
      assert FakeDns.records(dns) == []
    end

    test "keeps everything when the provider refuses", %{conn: conn, dns: dns} = context do
      installed!(context)
      FakeDns.refuse_deletions({:api_error, 403, "read only"})
      view = remove(open(conn))

      assert render(view) =~ "Stalwart was not removed. Its DNS records were not deleted."
      assert has_element?(view, "#mail-server")
      assert Stalwart.server()
      assert length(FakeDns.records(dns)) == 6
    end
  end
end
