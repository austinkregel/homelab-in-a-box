defmodule HomelabWeb.CatalogStalwartStackTest do
  @moduledoc "Stalwart's row in the catalog, and the dialog that installs it."
  use HomelabWeb.ConnCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.{Deployments, FakeDns, MailDaemon, StackDaemon, Stalwart}
  alias Homelab.Mocks.{DockerClient, Orchestrator}
  alias Homelab.Stalwart.Password
  alias HomelabWeb.DaisyClasses

  @answers %{
    "space" => "new",
    "mail_domain" => "example.test",
    "domain" => "mail.example.test",
    "inbox" => "Inbox"
  }

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Orchestrator, :list_services, fn -> {:ok, []} end)
    stub(Orchestrator, :list_volumes, fn -> {:ok, []} end)
    StackDaemon.put_env(:application_catalogs, [])
    StackDaemon.put_env(:docker_client, DockerClient)
    daemon = MailDaemon.start()
    %{daemon: daemon, dns: MailDaemon.ready_for_mail!("example.test")}
  end

  defp open_dialog(conn) do
    {:ok, view, _html} = live(conn, ~p"/catalog?install=stalwart")
    assert has_element?(view, "#install-stalwart-dialog")
    view
  end

  defp submit(view, attrs \\ %{}) do
    view
    |> element("#install-stalwart-form")
    |> render_submit(%{"stack" => Map.merge(@answers, attrs)})
  end

  defp change(view, attrs),
    do: view |> element("#install-stalwart-form") |> render_change(%{"stack" => attrs})

  test "is in the Curated list, and opens the dialog", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/catalog")
    view |> element("#catalog-tab-curated") |> render_click()
    assert has_element?(view, "#catalog-stacks #catalog-stack-stalwart", "1 app · 4 ports")

    view |> element("#catalog-stack-stalwart") |> render_click()
    assert has_element?(view, "#install-stalwart-dialog")

    view |> element("#install-stalwart-cancel") |> render_click()
    refute has_element?(view, "#install-stalwart-dialog")
  end

  test "suggests an address and says what comes with it", %{conn: conn} do
    view = open_dialog(conn)

    assert has_element?(view, "#install-stalwart-domain[value='mail.example.test']")
    assert has_element?(view, "#install-stalwart-inbox[value='inbox']")
    assert has_element?(view, "#install-stalwart-inbox-domain", "@example.test")

    for port <- ~w(25 465 587 993),
        do: assert(has_element?(view, "#install-stalwart-ports", port))

    assert has_element?(view, "#install-stalwart-also", "1 MX and 5 SRV records in UniFi Network")
    assert has_element?(view, "#install-stalwart-also", "Certificate for mail.example.test")
    assert has_element?(view, "#install-stalwart-inside", "No mail leaves your network")
    assert DaisyClasses.find(render(view)) == []
  end

  test "the address follows the domain until one is typed", %{conn: conn} do
    insert(:dns_zone, name: "example.net")
    view = open_dialog(conn)

    change(view, %{"mail_domain" => "example.net"})
    assert has_element?(view, "#install-stalwart-domain[value='mail.example.net']")
    assert has_element?(view, "#install-stalwart-inbox-domain", "@example.net")

    change(view, %{"domain" => "post.example.net"})
    change(view, %{"mail_domain" => "example.test"})
    assert has_element?(view, "#install-stalwart-domain[value='post.example.net']")
  end

  test "suggests no address under a wildcard, and refuses one", %{conn: conn} do
    MailDaemon.setting("wildcard_domains", "example.test")
    view = open_dialog(conn)
    assert has_element?(view, "#install-stalwart-domain[value='server.mail.example.test']")

    html = change(view, %{"domain" => "mail.example.test"})
    assert html =~ "is covered by the wildcard certificate for *.example.test"
  end

  test "refuses an inbox that is no address, or is the administrator", %{conn: conn} do
    view = open_dialog(conn)
    assert change(view, %{"inbox" => "in box"}) =~ "can have letters, digits, dots and dashes"
    assert change(view, %{"inbox" => "admin"}) =~ "is the administrator&#39;s account"
  end

  test "installs with the answers and goes to its release", %{conn: conn} do
    view = open_dialog(conn)
    submit(view)

    {path, flash} = assert_redirect(view, 10_000)
    assert flash["info"] =~ "Installing Stalwart in Mail."

    assert [app] = Deployments.list_deployments()
    assert path == "/deployments/#{app.id}?tab=releases"
    assert app.domain == "mail.example.test"
    assert %{domain: "example.test", inbox: "inbox"} = Stalwart.server()
    assert {:ok, _password} = Password.fetch(app.id, "inbox")

    {:ok, view, _html} = live(conn, ~p"/catalog?install=stalwart")
    refute has_element?(view, "#install-stalwart-dialog")

    assert has_element?(
             view,
             "a#catalog-stack-stalwart[href='/settings?section=mail']",
             "Installed in Mail"
           )
  end

  test "names the mail records that are there, and installs nothing", %{conn: conn, dns: dns} do
    FakeDns.add(dns, %{type: "MX", name: "example.test", value: "mx.example.net"})

    view = open_dialog(conn)
    submit(view)
    _ = render_async(view, 5_000)

    assert has_element?(view, "#install-stalwart-error", "MX example.test → mx.example.net")
    assert Deployments.list_deployments() == []
    assert [%{value: "mx.example.net"}] = FakeDns.records(dns)
  end

  test "says what an earlier one left", %{conn: conn} do
    volume = "homelab-mail-stalwart-var-lib-stalwart"
    stub(Orchestrator, :list_volumes, fn -> {:ok, [%{name: volume}]} end)

    view = open_dialog(conn)
    submit(view)
    _ = render_async(view, 5_000)

    assert has_element?(view, "#install-stalwart-error", volume)
    assert has_element?(view, "#install-stalwart-error", "An earlier Stalwart left its mail")
    assert Deployments.list_deployments() == []
  end

  test "needs a DNS zone", %{conn: conn} do
    Homelab.Repo.delete_all(Homelab.Networking.DnsZone)
    view = open_dialog(conn)
    submit(view, %{"mail_domain" => ""})
    assert render_async(view, 5_000) =~ "needs a DNS zone. Add one under Domains"
    assert Deployments.list_deployments() == []
  end
end
