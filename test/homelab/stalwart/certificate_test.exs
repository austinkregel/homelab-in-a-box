defmodule Homelab.Stalwart.CertificateTest do
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{AcmeStore, MailDaemon, Stalwart}
  alias Homelab.Deployments.ReleaseSteps.CopyMailCertificate
  alias Homelab.Mocks.DockerClient
  alias Homelab.Services.{ActivityLog, MailUpkeep}
  alias Homelab.Stalwart.{Certificate, Roles, Server}

  setup :set_mox_global
  setup :verify_on_exit!

  @host "mail.example.test"
  @hup {:post, "/containers/stalwart/kill?signal=HUP"}

  setup do
    daemon = MailDaemon.start()

    deployment =
      insert(:deployment,
        tenant: insert(:tenant, slug: "mail"),
        app_template: insert(:app_template, Roles.template(:server)),
        domain: @host,
        external_id: "stalwart"
      )

    {:ok, :ok} =
      Repo.transaction(fn ->
        Roles.created!(%{server: deployment}, %{domain: "example.test", inbox: "inbox"})
      end)

    Server.set_up!(Stalwart.server(), "API_key")
    %{daemon: daemon, deployment: deployment}
  end

  defp install(context), do: CopyMailCertificate.run(%{}, %{deployment: context.deployment})

  defp installed(context, certificate) do
    MailDaemon.traefik_holds(context.daemon, [certificate])
    assert {:ok, _} = install(context)
  end

  defp hups(context), do: Enum.count(MailDaemon.calls(context.daemon), &(&1 == @hup))

  describe "the step of the install" do
    test "copies the certificate and its key, and nothing else Traefik has", context do
      own = AcmeStore.certificate([@host])
      wildcard = AcmeStore.certificate(["example.org", "*.example.org"])
      MailDaemon.traefik_holds(context.daemon, [wildcard, own])

      assert {:ok, %{"host" => @host}} = install(context)

      assert MailDaemon.copied(context.daemon) == Map.take(own, [:certificate, :key])
      assert [helper | _] = MailDaemon.containers(context.daemon)

      assert [%{"Source" => "homelab-mail-stalwart-etc-stalwart-certificate"}] =
               helper.body["HostConfig"]["Mounts"]

      written = inspect(MailDaemon.containers(context.daemon), limit: :infinity)
      refute written =~ inspect(wildcard.key)
      assert MailDaemon.left(context.daemon) == []
    end

    test "has Stalwart read it, signed in with the key of HIAB", context do
      installed(context, AcmeStore.certificate([@host]))

      assert [{["apply" | _], plan}] = MailDaemon.cli_runs(context.daemon)
      assert plan =~ "/etc/stalwart-certificate/cert.pem"
      assert plan =~ "/etc/stalwart-certificate/key.pem"

      assert %{body: %{"Env" => env}} = List.last(MailDaemon.containers(context.daemon))
      assert ["STALWART_URL=" <> _, "STALWART_TOKEN=API_key"] = env

      assert hups(context) == 1
      assert %{certificate_expires_at: %DateTime{}, certificate_error: nil} = Stalwart.server()
    end

    test "never takes one that names anything else, and fails with what Traefik says", context do
      MailDaemon.traefik_holds(context.daemon, [AcmeStore.certificate([@host, "example.test"])])

      MailDaemon.traefik_is(context.daemon, "running", """
      \e[90m2026-12-31T05:46:30Z\e[0m \e[31mERR\e[0m \e[1mUnable to obtain ACME certificate\e[0m \e[36merror=\e[0m"other.example.test: refused"
      \e[90m2026-12-31T05:46:31Z\e[0m \e[31mERR\e[0m \e[1mUnable to obtain ACME certificate\e[0m \e[36merror=\e[0m"[mail.example.test]: invalid token"
      """)

      assert {:error, message} = install(context)

      assert message ==
               "Traefik did not get a certificate for mail.example.test. It says: " <>
                 ~s(ERR Unable to obtain ACME certificate error="[mail.example.test]: invalid token")

      assert MailDaemon.copied(context.daemon) == nil
      assert MailDaemon.containers(context.daemon) == []
    end

    test "says when Traefik does not run", context do
      MailDaemon.traefik_is(context.daemon, "exited")
      assert {:error, message} = install(context)
      assert message =~ "Traefik's container is exited."
    end

    test "is skipped while Stalwart has the certificate of its address", context do
      ctx = %{deployment: context.deployment}
      assert CopyMailCertificate.skip?(%{}, ctx) == :run

      installed(context, AcmeStore.certificate([@host]))
      assert {:skip, _} = CopyMailCertificate.skip?(%{}, ctx)
    end
  end

  describe "at another address" do
    @moved "post.example.test"

    setup context do
      old = AcmeStore.certificate([@host])
      installed(context, old)

      moved = context.deployment |> Ecto.Changeset.change(domain: @moved) |> Repo.update!()
      %{old: old, deployment: moved}
    end

    test "the step gives Stalwart the certificate and the name of that one", context do
      assert CopyMailCertificate.skip?(%{}, %{deployment: context.deployment}) == :run

      new = AcmeStore.certificate([@moved], 80)
      MailDaemon.traefik_holds(context.daemon, [context.old, new])
      assert {:ok, %{"host" => @moved}} = install(context)

      assert MailDaemon.copied(context.daemon) == Map.take(new, [:certificate, :key])
      assert %{certificate_name: @moved} = Stalwart.server()

      assert {["apply" | _], plan} = List.last(MailDaemon.cli_runs(context.daemon))
      assert plan =~ ~s("defaultHostname":"#{@moved}")
    end

    test "the daily look stays with the certificate Stalwart was given", context do
      new = AcmeStore.certificate([@moved], 80)
      MailDaemon.traefik_holds(context.daemon, [context.old, new])

      assert Certificate.refresh() == :ok
      assert MailDaemon.copied(context.daemon) == Map.take(context.old, [:certificate, :key])
      assert %{certificate_name: @host} = Stalwart.server()
    end
  end

  describe "the daily look" do
    test "copies a renewed certificate and has Stalwart read it", context do
      installed(context, AcmeStore.certificate([@host], 20))
      renewed = AcmeStore.certificate([@host], 80)
      MailDaemon.traefik_holds(context.daemon, [renewed])

      assert Certificate.refresh() == :ok

      assert MailDaemon.copied(context.daemon) == Map.take(renewed, [:certificate, :key])
      assert hups(context) == 2
      # The administrator's password may be another one by now.
      assert length(MailDaemon.cli_runs(context.daemon)) == 1

      assert DateTime.diff(Stalwart.server().certificate_expires_at, DateTime.utc_now(), :day) >
               70

      assert [%{level: :info, message: message}] = ActivityLog.recent(1)
      assert message =~ "renewed certificate for mail.example.test"
    end

    test "leaves Stalwart alone while the certificate is the same", context do
      installed(context, AcmeStore.certificate([@host]))

      assert Certificate.refresh() == :ok
      assert hups(context) == 1
    end

    test "says when Traefik is late to renew it, and what Traefik says", context do
      installed(context, AcmeStore.certificate([@host], 28, 62))

      MailDaemon.traefik_is(context.daemon, "running", """
      2026-12-31T05:46:31Z ERR Error renewing certificate from LE: {mail.example.test []} error="no such host"
      """)

      due = Date.utc_today() |> Date.add(-2) |> Date.to_iso8601()
      assert {:error, {:certificate_overdue, _, _}} = Certificate.refresh()
      assert Stalwart.server().certificate_error =~ "Traefik was to renew it from #{due}"
      assert Stalwart.server().certificate_error =~ "no such host"

      MailDaemon.traefik_holds(context.daemon, [AcmeStore.certificate([@host], 89)])
      assert Certificate.refresh() == :ok
      assert Stalwart.server().certificate_error == nil
    end

    test "gives Traefik a day to look, and a short-lived one a day from when it was made",
         context do
      for {days, since} <- [{30, 60}, {6, 0}] do
        installed(context, AcmeStore.certificate([@host], days, since))
        assert Certificate.refresh() == :ok
      end
    end

    test "says why it failed, on the server and in Activity, until it works again", context do
      own = AcmeStore.certificate([@host])
      installed(context, own)
      MailDaemon.traefik_holds(context.daemon, [])

      assert {:error, {:no_certificate_only_for, @host}} = Certificate.refresh()
      assert Stalwart.server().certificate_error =~ "no certificate whose only name is"
      assert [%{level: :error, message: message}] = ActivityLog.recent(1)
      assert message =~ "The mail server's certificate was not renewed"

      MailDaemon.traefik_holds(context.daemon, [own])
      assert Certificate.refresh() == :ok
      assert Stalwart.server().certificate_error == nil
    end

    test "tells Stalwart again when it could not the last time", context do
      installed(context, AcmeStore.certificate([@host], 20))
      MailDaemon.traefik_holds(context.daemon, [AcmeStore.certificate([@host], 80)])

      MailDaemon.refuse_signals(context.daemon, true)
      assert {:error, {:certificate_not_reloaded, _}} = Certificate.refresh()

      MailDaemon.refuse_signals(context.daemon, false)
      before = hups(context)
      assert Certificate.refresh() == :ok
      assert hups(context) == before + 1
    end

    test "does nothing without a server, or before its install copied one", context do
      assert Certificate.refresh() == :ok
      assert Stalwart.server().certificate_error == nil

      Repo.delete!(context.deployment)
      assert Certificate.refresh() == :ok
      assert MailDaemon.containers(context.daemon) == []
    end

    test "is taken by a service, and again after its interval", context do
      Application.put_env(:homelab, :docker_client, DockerClient)

      on_exit(fn ->
        Application.put_env(:homelab, :docker_client, Homelab.Docker.PlainEngineClient)
      end)

      installed(context, AcmeStore.certificate([@host], 20))
      MailDaemon.traefik_holds(context.daemon, [AcmeStore.certificate([@host], 80)])

      service = start_supervised!({MailUpkeep, first_after: :timer.hours(1)})
      send(service, :refresh)
      _ = :sys.get_state(service)

      assert hups(context) == 2
    end
  end
end
