defmodule Homelab.Stalwart.ExemptionsTest do
  @moduledoc "Which addresses Stalwart is told never to block, and when."
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{MailDaemon, Networking, StackDaemon, Stalwart}
  alias Homelab.Mocks.DockerClient
  alias Homelab.Services.{ActivityLog, MailUpkeep}
  alias Homelab.Stalwart.{Exemptions, Plan, Roles, Server}

  setup :set_mox_global

  setup do
    StackDaemon.put_env(:docker_client, DockerClient)
    daemon = MailDaemon.start()

    deployment =
      insert(:deployment,
        tenant: insert(:tenant, slug: "mail"),
        app_template: insert(:app_template, Roles.template(:server)),
        domain: "mail.example.test",
        external_id: "stalwart"
      )

    {:ok, :ok} =
      Repo.transaction(fn ->
        Roles.created!(%{server: deployment}, %{domain: "example.test", inbox: "inbox"})
      end)

    MailDaemon.on_networks(daemon, "stalwart", %{"mail" => "172.19.0.1", "web" => "172.20.0.1"})
    MailDaemon.on_networks(daemon, "homelab-traefik", %{"web" => "172.20.0.1"})
    %{daemon: daemon, deployment: deployment}
  end

  defp set_up(_context), do: Server.set_up!(Stalwart.server(), "API_key")

  # The addresses of each time Stalwart was told, and what it was asked to do besides.
  defp told(daemon) do
    for {["apply" | _], plan} <- MailDaemon.cli_runs(daemon) do
      case Jason.decode!(plan) do
        %{"object" => "AllowedIp", "@type" => "reconcile", "value" => rows} ->
          Enum.sort(for {_, row} <- rows, do: row["address"])

        %{"object" => "Action", "value" => %{"reload" => %{"@type" => type}}} ->
          type
      end
    end
  end

  defp host, do: List.wrap(Networking.host_ip())

  describe "once it is set up" do
    setup :set_up

    test "the gateways of its networks and of Traefik's, and this host, are exempted",
         %{daemon: daemon} do
      MailDaemon.on_networks(daemon, "homelab-traefik", %{"apps" => "172.21.0.1"})
      assert {:ok, _} = Exemptions.follow(nil)

      gateways = ["172.19.0.1", "172.20.0.1", "172.21.0.1"]
      assert told(daemon) == [Enum.sort(gateways ++ host()), "ReloadSettings"]
      assert MailDaemon.left(daemon) == []
    end

    test "it is told once, until it is started again or its networks change",
         %{daemon: daemon} do
      assert {:ok, done} = Exemptions.follow(nil)
      assert {:ok, ^done} = Exemptions.follow(done)
      assert length(told(daemon)) == 2

      # What a release that gives the app a network of its own does.
      MailDaemon.on_networks(daemon, "stalwart", %{"own" => "172.30.0.1"})
      assert {:ok, moved} = Exemptions.follow(done)

      assert [_, _, addresses, "ReloadSettings"] = told(daemon)
      assert addresses == Enum.sort(["172.20.0.1", "172.30.0.1" | host()])

      MailDaemon.started(daemon, "2026-12-31T02:00:00Z")
      assert {:ok, _} = Exemptions.follow(moved)
      assert length(told(daemon)) == 6
    end

    test "one the operator made stays theirs", %{daemon: daemon} do
      MailDaemon.answer_cli(daemon, fn
        ["query", "AllowedIp" | _], _ ->
          rows = [
            %{address: "172.19.0.1", reason: "mine"},
            %{address: "172.20.0.1", reason: Plan.exemption_reason()}
          ]

          {0, Enum.map_join(rows, "\n", &Jason.encode!/1)}

        _, _ ->
          {0, ""}
      end)

      assert {:ok, _} = Exemptions.follow(nil)
      assert [addresses, "ReloadSettings"] = told(daemon)
      assert addresses == Enum.sort(["172.20.0.1" | host()])
    end

    test "a router is not one of them", %{daemon: daemon} do
      MailDaemon.on_networks(daemon, "stalwart", %{"macvlan0" => "192.0.2.1"})
      assert {:ok, _} = Exemptions.follow(nil)
      assert [addresses | _] = told(daemon)
      assert addresses == Enum.sort(["172.20.0.1" | host()])
    end

    test "on a daemon in a Swarm, the bridge its overlays publish ports through is one",
         %{daemon: daemon} do
      MailDaemon.on_networks(daemon, "stalwart", %{"overlay1" => "", "overlay2" => ""})
      assert {:ok, _} = Exemptions.follow(nil)
      assert [addresses | _] = told(daemon)
      assert addresses == Enum.sort(["172.18.0.1", "172.20.0.1" | host()])
    end

    test "it is not told while it does not run, and is once it does", %{daemon: daemon} do
      {:ok, done} = Exemptions.follow(nil)
      MailDaemon.started(daemon, "2026-12-31T02:00:00Z", "starting")
      assert Exemptions.follow(done) == {:ok, nil}
      assert length(told(daemon)) == 2
    end

    test "what it was told is not forgotten while Docker does not answer", context do
      {:ok, done} = Exemptions.follow(nil)
      stub(DockerClient, :get, fn _, _ -> {:error, {:connection_error, :econnrefused}} end)
      assert Exemptions.follow(done) == {:ok, done}
      assert Stalwart.server().exemption_error == nil
      assert length(told(context.daemon)) == 2
    end

    test "a refusal is on the server and once in Activity, until it works again",
         %{daemon: daemon} do
      MailDaemon.answer_cli(daemon, fn _, _ -> {1, "error: Unauthorized"} end)
      before = length(ActivityLog.recent(100))

      for _try <- 1..2,
          do: assert({:error, {:stalwart_cli_failed, _}} = Exemptions.follow(nil))

      assert Stalwart.server().exemption_error =~ "Unauthorized"
      assert [%{level: :error, message: message}] = ActivityLog.recent(1)
      assert message =~ "Stalwart was not told to let the apps on this machine in"
      assert length(ActivityLog.recent(100)) == before + 1

      MailDaemon.answer_cli(daemon, fn _, _ -> {0, ""} end)
      assert {:ok, _} = Exemptions.follow(nil)
      assert Stalwart.server().exemption_error == nil
    end

    test "being stopped while it is told is no refusal", %{daemon: daemon} do
      MailDaemon.answer_cli(daemon, fn _, _ ->
        MailDaemon.started(daemon, "2026-12-31T02:00:00Z", "starting")
        {1, "error: connection refused"}
      end)

      assert Exemptions.follow(nil) == {:ok, nil}
      assert Stalwart.server().exemption_error == nil
    end

    test "a service follows them", %{daemon: daemon} do
      service = start_supervised!({MailUpkeep, first_after: :timer.hours(1)})
      for _look <- 1..2, do: send(service, :follow_exemptions)
      _ = :sys.get_state(service)
      assert [_, "ReloadSettings"] = told(daemon)

      # Somebody can have deleted one.
      for look <- [:refresh, :follow_exemptions], do: send(service, look)
      _ = :sys.get_state(service)
      assert [_, _, _, "ReloadSettings"] = told(daemon)
    end
  end

  test "nothing is told without a server, or before it is set up", %{daemon: daemon} = context do
    assert Exemptions.follow(nil) == {:ok, nil}
    Repo.delete!(context.deployment)
    assert Exemptions.follow(nil) == {:ok, nil}
    assert MailDaemon.containers(daemon) == []
  end
end
