defmodule Homelab.Stalwart.InstallDaemonTest do
  @moduledoc """
  Installs Stalwart's own image on a real daemon (`:integration`; see `Homelab.LiveStack`),
  behind a Traefik that orders from a certificate authority of our own, with a stand-in for
  the DNS provider and mail apps on other networks.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 900_000

  import Homelab.LiveApp, except: [start_traefik!: 1, start_traefik!: 2]
  import Homelab.LiveMail
  import Homelab.LiveStack
  import Homelab.Factory, only: [insert: 2]
  import Mox, only: [set_mox_global: 1]

  alias Homelab.{Backups, BackupTarget, Storage}
  alias Homelab.{Deployments, FakeDns, LiveTraefik, MailDaemon, Repo, StackDaemon, Stalwart}
  alias Homelab.Deployments.{Deployment, ReleaseRunner, RouteNetwork, SpecBuilder}
  alias Homelab.Docker.Client
  alias Homelab.Infrastructure.AcmeCertificates

  alias Homelab.Stalwart.{
    Accounts,
    Certificate,
    Cli,
    Exemptions,
    Install,
    Password,
    Plan,
    Records,
    Roles
  }

  @space "mail"
  @host "mail.example.test"
  @moved "post.example.test"
  @app "hiabtest-mail-app"
  @other_app "hiabtest-other-app"
  @neighbour "hiabtest-neighbour"
  @first_network "aaa-hiabtest"
  @answers %{
    "space" => "new",
    "mail_domain" => "example.test",
    "domain" => @host,
    "inbox" => "inbox"
  }

  setup :set_mox_global

  setup do
    # The last to run, once the app is off the network.
    on_exit(fn ->
      url = System.fetch_env!("HOMELAB_TEST_PLAIN_DOCKER_URL")
      assert %{status: status} = Req.delete!("#{url}/networks/#{@first_network}")
      assert status in [204, 404]
    end)

    start!(@space, plain: true)
    without_ingress_or_dns!()
    StackDaemon.put_env(:mail_certificate_poll_ms, 1_000)
    StackDaemon.put_env(:mail_setup_poll_ms, 1_000)
    %{dns: MailDaemon.ready_for_mail!("example.test")}
  end

  test "takes mail for its domain and refuses every other, after an install that failed",
       %{dns: dns} do
    fails_without_a_certificate!(dns)
    authority = start_authority!()
    traefik = start_traefik!(authority, [@host])
    start_app!([@host, @moved])
    start_app!([@host], @other_app, ingress())
    machine = machine!()

    assert {:ok, %{space: space, release: release}} = Install.run(@answers, nil)
    run!(release)

    assert [app] = Deployments.list_deployments()
    assert app.tenant_id == space.id
    assert health(app) == "healthy"
    assert helpers_left() == []

    assert Enum.sort(for {port, _} <- published_ports(app), do: port) ==
             ["25/tcp", "465/tcp", "587/tcp", "993/tcp"]

    start_app!([@host], @neighbour, "homelab_tenant_#{@space}")
    shows_its_web_port_to_its_space_only!(app, traefik, machine)

    {:ok, password} = Password.fetch(app.id, "inbox")
    inbox = {"inbox@example.test", password}

    refuses_other_domains!(inbox)
    delivers_to_the_catch_all!(inbox)
    logs_who_connects!(app, machine)
    lets_every_app_in_after_one_failed!(app, inbox)
    blocks_a_device_for_a_while!(app, inbox, machine)
    sends_no_notices!(app, inbox)
    serves_its_own_certificate!()
    serves_its_web_admin!(traefik)
    another_catch_all!(inbox)
    comes_back_from_a_backup!(app)
    follows_a_renewal!(authority)
    downloads_nothing!(app)
    moves_to_another_address!(app, dns, inbox, machine)
    starts_as_new_without_its_mail!(app, inbox)
    removes_it!(app, dns)
  end

  defp fails_without_a_certificate!(dns) do
    StackDaemon.put_env(:mail_certificate_timeout_ms, 1_000)

    assert {:ok, %{release: release}} = Install.run(@answers, nil)
    assert {:cancel, {:rolled_back, reason}} = ReleaseRunner.run(release.id, owner: "t")
    assert inspect(reason) =~ "There is no Traefik container."

    assert Repo.all(Deployment) == []
    assert Stalwart.server() == nil
    assert Homelab.Tenants.get_tenant_by_slug(@space) == {:error, :not_found}
    assert FakeDns.records(dns) == []
    assert helpers_left() == []
    assert named("/containers/json?all=true&", "homelab_#{@space}_") == []
    assert %{"Volumes" => volumes} = named("/volumes?", "homelab-#{@space}-")
    assert volumes in [nil, []]
    StackDaemon.put_env(:mail_certificate_timeout_ms, 120_000)
  end

  # Traefik and the machine itself reach it too. Another app gets there by no name or address
  # of the server, nor does a device.
  defp shows_its_web_port_to_its_space_only!(app, traefik, machine) do
    assert Enum.sort(networks(app)) ==
             Enum.sort(["homelab_tenant_#{@space}", RouteNetwork.name(app)])

    name = container_name(app)
    endpoints = inspect!(app)["NetworkSettings"]["Networks"]
    addresses = for {_network, %{"IPAddress" => address}} <- endpoints, do: address

    assert LiveTraefik.connect(@neighbour, name, 8080) == "open"

    for from <- [@app, @other_app], host <- [name | addresses] do
      assert {^from, ^host, "closed" <> _} = {from, host, LiveTraefik.connect(from, host, 8080)}
    end

    assert {0, _} = exec!(traefik, ["nc", "-z", "-w", "3", name, "8080"])
    for host <- addresses, do: assert({0, _} = exec!("hiabtest-host", ["nc", "-z", host, "8080"]))

    assert {:error, :econnrefused} = :gen_tcp.connect(machine, 8080, [:binary], 5_000)
  end

  defp refuses_other_domains!({user, _} = inbox) do
    assert {550, _} = send!(@host, 25, "news@example.net", "sam@example.org")
    assert {550, _} = send!(@host, 465, user, "sam@example.org", inbox)
    assert {550, _} = send!(@host, 587, user, "sam@example.org", inbox)
  end

  defp delivers_to_the_catch_all!(inbox) do
    to = "nobody@example.test"
    assert {250, _} = send!(@host, 25, "news@example.net", to, {"", ""}, "From outside")
    assert {250, _} = send!(@host, 465, "inbox@example.test", to, inbox, "From an app")
    received = &(Enum.sort(&1) == ["From an app", "From outside"])
    assert eventually(fn -> subjects!(@host, inbox) end, received)
  end

  defp logs_who_connects!(app, machine) do
    {_greeting, address} = greet_from_outside!(machine)
    line = ~r/smtp\.ehlo.*remoteIp = #{Regex.escape(address)},.*outside\.example\.net/
    assert eventually(fn -> log(app) end, &(&1 =~ line))
  end

  # It logs every download and every failed one, with the address.
  defp downloads_nothing!(app) do
    refute log(app) =~ ~r{https?://}
  end

  # The one Traefik ordered, at each port that has TLS from the start.
  defp serves_its_own_certificate! do
    assert {:ok, certificates} = AcmeCertificates.list()
    assert %{certificate: certificate} = AcmeCertificates.only_for(certificates, @host)
    for port <- [465, 993], do: assert(certificate!(@host, port) == plain(certificate))
  end

  # Asked from Traefik's own container, at its own address: the route takes local ones only.
  defp serves_its_web_admin!(traefik) do
    ask = fn path ->
      host = ["--header", "Host: #{@host}"]
      url = "https://homelab-traefik#{path}"
      exec!(traefik, ["wget", "-qO-", "--no-check-certificate"] ++ host ++ [url])
    end

    assert {0, page} = ask.("/admin/")
    assert page =~ "<html"
  end

  defp another_catch_all!(inbox) do
    server = Stalwart.server()

    assert Accounts.read(server) ==
             {:ok,
              %{
                catch_all: "inbox@example.test",
                addresses: ["admin@example.test", "inbox@example.test"]
              }}

    assert Accounts.put_catch_all(server, "admin@example.test") == :ok
    assert {:ok, %{catch_all: "admin@example.test"}} = Accounts.read(server)

    {:ok, password} = Password.fetch(server.deployment_id, "admin")
    assert {250, _} = send!(@host, 25, "news@example.net", "else@example.test", {"", ""}, "Moved")
    admin = {"admin@example.test", password}
    assert eventually(fn -> subjects!(@host, admin) end, &(&1 == ["Moved"]))
    refute "Moved" in subjects!(@host, inbox)
  end

  defp comes_back_from_a_backup!(app) do
    # HIAB backs up only to a folder that is mounted into its container, when it has one.
    StackDaemon.in_container(false)
    BackupTarget.configure_local(compression: "gzip", daemon: false)
    {:ok, password} = Password.fetch(app.id, "admin")
    received = fn -> subjects!(@host, {"admin@example.test", password}) end

    job = insert(:backup_job, deployment: app)
    assert {:ok, job} = Backups.execute_backup(job)
    assert {job.status, job.error_message} == {:completed, nil}

    assert Enum.sort(for mount <- job.manifest["mounts"], do: mount["path"]) ==
             ["/etc/stalwart", "/var/lib/stalwart"]

    assert eventually(fn -> health(app) end, &(&1 == "healthy"))
    to = "else@example.test"
    assert {250, _} = send!(@host, 25, "news@example.net", to, {"", ""}, "After the backup")
    assert eventually(received, &("After the backup" in &1))

    assert {:ok, restore} = Backups.request_restore(job.id)

    assert {:ok, restore} =
             Backups.start_restore(
               Repo.preload(restore, backup_job: [deployment: [:tenant, :app_template]])
             )

    assert {:ok, restore} = Backups.run_restore(restore)
    assert {restore.status, restore.error_message} == {:completed, nil}

    assert eventually(fn -> health(app) end, &(&1 == "healthy"))
    assert received.() == ["Moved"]
  end

  # A Traefik that has ordered nothing yet orders another one, as it does to renew.
  defp follows_a_renewal!(authority) do
    before = certificate!(@host, 993)
    assert {:ok, _} = Client.delete("/containers/homelab-traefik?force=true&v=true")
    start_traefik!(authority, [@host])

    assert eventually(&AcmeCertificates.list/0, fn {:ok, certificates} ->
             AcmeCertificates.only_for(certificates, @host) != nil
           end)

    assert Certificate.refresh() == :ok
    assert eventually(fn -> certificate!(@host, 993) end, &(&1 != before))
    serves_its_own_certificate!()
  end

  # Every app is seen at the gateway of one network of the server.
  defp lets_every_app_in_after_one_failed!(app, inbox) do
    assert %{"hung up" => _} = many_refused!(@host, 50)

    assert {:ok, done} = Exemptions.follow(nil)
    assert is_list(subjects!(@host, inbox, @other_app))
    assert sign_in_to_send!(@host, inbox, @other_app) == 235
    assert many_refused!(@host, 50) == %{"550" => 50}
    assert is_list(subjects!(@host, inbox, @other_app))
    assert sign_in_to_send!(@host, inbox, @other_app) == 235

    # Docker takes the first network by name, so this one is the gateway from here on.
    before = seen_from(app)
    assert {:ok, _} = Client.post("/networks/create", %{"Name" => @first_network})
    id = inspect!(app)["Id"]
    assert {:ok, _} = Client.post("/networks/#{@first_network}/connect", %{"Container" => id})

    assert {:ok, moved} = Exemptions.follow(done)
    assert moved != done
    assert many_refused!(@host, 50) == %{"550" => 50}
    assert seen_from(app) != before
    assert is_list(subjects!(@host, inbox, @other_app))
    assert sign_in_to_send!(@host, inbox, @other_app) == 235
  end

  defp seen_from(app) do
    line = ~r/smtp\.ehlo.*remoteIp = ([\d.]+),.*app\.example\.net/
    assert [_, address] = line |> Regex.scan(log(app)) |> List.last()
    address
  end

  defp blocks_a_device_for_a_while!(app, {user, _} = inbox, machine) do
    {:ok, password} = Password.fetch(app.id, "admin")
    admin = {"admin@example.test", password}

    limits = %{
      "authBanRate" => %{"count" => 3, "period" => 86_400_000},
      "authBanPeriod" => 20_000
    }

    plan = Jason.encode!(%{"@type" => "update", "object" => "Security", "value" => limits})
    assert :ok = Cli.apply(inspect!(app)["Id"], admin, plan)
    assert :ok = Cli.apply(inspect!(app)["Id"], admin, Plan.reload())

    assert sign_in_from_outside(machine, inbox) == :signed_in
    assert eventually(fn -> sign_in_from_outside(machine, {user, "wrong"}) end, &(&1 == :hung_up))
    assert sign_in_from_outside(machine, inbox) == :hung_up
    assert is_list(subjects!(@host, inbox))
    assert eventually(fn -> sign_in_from_outside(machine, inbox) end, &(&1 == :signed_in))
  end

  defp sends_no_notices!(app, inbox) do
    {:ok, password} = Password.fetch(app.id, "admin")

    for login <- [inbox, {"admin@example.test", password}] do
      url = "http://#{container_name(app)}:8080"
      answer = ask_for_push!(url, login, "https://push.example.net/hook", @neighbour)
      assert ["error", %{"type" => "forbidden"}, _] = answer
    end
  end

  defp container_name(app), do: String.trim_leading(inspect!(app)["Name"], "/")

  defp moves_to_another_address!(app, dns, inbox, machine) do
    kept = subjects!(@host, inbox)
    assert kept != []
    old = certificate!(@host, 993)
    app = Deployments.get_deployment!(app.id)
    assert {:ok, app} = Deployments.update_deployment(app, %{"domain" => @moved})
    assert {:ok, release} = Deployments.reconverge_release(app)
    run!(release)

    assert {:ok, certificates} = AcmeCertificates.list()
    assert %{certificate: certificate} = AcmeCertificates.only_for(certificates, @moved)
    assert plain(certificate) != old
    for port <- [465, 993], do: assert(certificate!(@moved, port) == plain(certificate))
    assert Stalwart.server().certificate_name == @moved

    assert {greeting, _address} = greet_from_outside!(machine)
    assert greeting =~ @moved

    values = for {_type, _name, value, _port} <- FakeDns.listing(dns, ~w(MX SRV)), do: value
    assert values == List.duplicate(@moved, 6)
    assert subjects!(@moved, inbox) == kept
  end

  # Its other two volumes are still there.
  defp starts_as_new_without_its_mail!(app, inbox) do
    assert {:ok, app} = Deployments.stop_deployment(Deployments.get_deployment!(app.id))
    %{source: data} = Enum.find(SpecBuilder.volumes(app), &(&1.target == Roles.data_path()))
    assert Storage.delete_volume(data, force: true) == :ok
    assert {:ok, release} = Deployments.start_deployment(app)
    run!(release)

    assert {550, _} = send!(@moved, 25, "news@example.net", "sam@example.org")
    assert subjects!(@moved, inbox) == []
    assert {:ok, certificates} = AcmeCertificates.list()
    assert %{certificate: certificate} = AcmeCertificates.only_for(certificates, @moved)
    for port <- [465, 993], do: assert(certificate!(@moved, port) == plain(certificate))
    assert {:ok, _} = Exemptions.follow(nil)
    downloads_nothing!(app)
  end

  defp removes_it!(app, dns) do
    assert {:ok, records} = Records.published(Stalwart.server())
    assert length(records) == 6
    assert Enum.all?(records, fn {_spec, published?} -> published? end)

    assert {:ok, _} = Deployments.destroy_deployment(Deployments.get_deployment!(app.id))
    assert FakeDns.records(dns) == []
    assert Stalwart.server() == nil
    assert named("/containers/json?all=true&", "homelab_#{@space}_") == []

    # The mail is still there.
    assert %{"Volumes" => volumes} = named("/volumes?", "homelab-#{@space}-")
    assert "homelab-mail-stalwart-var-lib-stalwart" in Enum.map(volumes, & &1["Name"])
  end
end
