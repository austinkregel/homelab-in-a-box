defmodule Homelab.Stalwart.InstallDaemonTest do
  @moduledoc """
  Installs Stalwart's own image on a real daemon (`:integration`; see `Homelab.LiveStack`),
  behind a Traefik that orders from a certificate authority of our own, with a stand-in for
  the DNS provider and a mail app on another network.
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

  alias Homelab.{Backups, BackupTarget}
  alias Homelab.{Deployments, FakeDns, MailDaemon, Repo, StackDaemon, Stalwart}
  alias Homelab.Deployments.{Deployment, ReleaseRunner}
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Infrastructure.AcmeCertificates
  alias Homelab.Stalwart.{Accounts, Certificate, Install, Password, Records}

  @space "mail"
  @host "mail.example.test"
  @answers %{
    "space" => "new",
    "mail_domain" => "example.test",
    "domain" => @host,
    "inbox" => "inbox"
  }

  setup :set_mox_global

  setup do
    start!(@space)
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
    start_app!(@host)

    assert {:ok, %{space: space, release: release}} = Install.run(@answers, nil)
    run!(release)

    assert [app] = Deployments.list_deployments()
    assert app.tenant_id == space.id
    assert health(app) == "healthy"
    assert helpers_left() == []

    assert Enum.sort(for {port, _} <- published_ports(app), do: port) ==
             ["25/tcp", "465/tcp", "587/tcp", "993/tcp"]

    {:ok, password} = Password.fetch(app.id, "inbox")
    inbox = {"inbox@example.test", password}

    refuses_other_domains!(inbox)
    delivers_to_the_catch_all!(inbox)
    logs_who_connects!(app)
    serves_its_own_certificate!()
    serves_its_web_admin!(traefik)
    another_catch_all!(inbox)
    comes_back_from_a_backup!(app)
    follows_a_renewal!(authority)
    downloads_nothing!(app)
    removes_it!(app, dns)
  end

  defp fails_without_a_certificate!(dns) do
    StackDaemon.put_env(:mail_certificate_timeout_ms, 1_000)

    assert {:ok, %{release: release}} = Install.run(@answers, nil)
    keep_network!()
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

  # A daemon in a Swarm does not always start a container on networks that no running
  # container is on, and answers that they are not found.
  defp keep_network! do
    start_container!("hiabtest-network", %{
      "Image" => HelperContainer.image(),
      "Cmd" => ["sleep", "100000"],
      "HostConfig" => %{"NetworkMode" => "homelab_tenant_#{@space}"}
    })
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

  defp logs_who_connects!(app) do
    address = greet_from_outside!()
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
