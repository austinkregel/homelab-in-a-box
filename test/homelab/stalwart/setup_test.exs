defmodule Homelab.Stalwart.SetupTest do
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{MailDaemon, StackDaemon, Stalwart}
  alias Homelab.Deployments.ReleaseSteps.SetUpMailServer
  alias Homelab.Stalwart.{Password, Plan, Roles, Server, Setup, WebAdmin}

  setup :verify_on_exit!

  @archive "the web admin"

  setup do
    daemon = MailDaemon.start()
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 200, @archive))

    StackDaemon.put_env(WebAdmin,
      plug: {Req.Test, __MODULE__},
      retry: false,
      sha256: Base.encode16(:crypto.hash(:sha256, @archive), case: :lower)
    )

    deployment =
      insert(:deployment,
        tenant: insert(:tenant, slug: "mail"),
        app_template: insert(:app_template, Roles.template(:server)),
        domain: "mail.example.test"
      )

    {:ok, :ok} =
      Homelab.Repo.transaction(fn ->
        Roles.created!(%{server: deployment}, %{domain: "example.test", inbox: "inbox"})
      end)

    %{daemon: daemon, deployment: deployment, server: Stalwart.server!(deployment.id)}
  end

  defp run(context), do: Setup.run(context.deployment, context.server)

  test "applies the settings in a recovery start that has no network", context do
    assert run(context) == :ok

    assert [seed, recovery, cli, normal, second_cli, key_cli] =
             MailDaemon.containers(context.daemon)

    assert MailDaemon.left(context.daemon) == []

    assert seed.files["seed/web-admin.zip"] == @archive
    assert Jason.decode!(seed.files["seed/config.json"])["path"] == "/var/lib/stalwart/data"

    # Its first start without the recovery mode sets `Asn` back, which looks clients up.
    assert normal.body["Env"] == []
    assert normal.body["HostConfig"] == recovery.body["HostConfig"]
    assert second_cli.body["HostConfig"]["NetworkMode"] == "container:#{normal.id}"

    for cli <- [second_cli, key_cli],
        do: assert("STALWART_USER=admin@example.test" in cli.body["Env"])

    assert {:post, "/containers/#{normal.id}/stop?t=30"} in MailDaemon.calls(context.daemon)

    assert %{"NetworkMode" => "none", "Mounts" => mounts} = recovery.body["HostConfig"]

    assert Enum.sort(for m <- mounts, do: {m["Source"], m["Target"]}) == [
             {"homelab-mail-stalwart-etc-stalwart", "/etc/stalwart"},
             {"homelab-mail-stalwart-etc-stalwart-certificate", "/etc/stalwart-certificate"},
             {"homelab-mail-stalwart-var-lib-stalwart", "/var/lib/stalwart"}
           ]

    assert cli.body["HostConfig"]["NetworkMode"] == "container:#{recovery.id}"
    assert {:post, "/containers/#{recovery.id}/stop?t=30"} in MailDaemon.calls(context.daemon)

    {:ok, password} = Password.fetch(context.deployment.id, "inbox")

    assert [{["apply" | _], plan}, {["apply" | _], last}, {["create", "ApiKey" | _], _}] =
             MailDaemon.cli_runs(context.daemon)

    assert plan =~ password
    assert last == Plan.after_migration()
  end

  test "stores that it is done, and the key HIAB signs in with, encrypted", context do
    assert context.server.set_up_at == nil
    assert run(context) == :ok

    server = Stalwart.server()
    assert %DateTime{} = server.set_up_at
    assert Server.login(server) == {:ok, {:api_key, "API_made"}}
    refute inspect(Repo.all(Password), limit: :infinity) =~ "API_made"
  end

  test "touches nothing once it is done, whatever the caller read before", context do
    assert run(context) == :ok
    before = MailDaemon.containers(context.daemon)

    assert run(context) == {:error, :mail_server_set_up}
    assert MailDaemon.containers(context.daemon) == before
    assert {:skip, _} = SetUpMailServer.skip?(%{}, %{deployment: context.deployment})
  end

  test "is not done when Stalwart makes no key", context do
    MailDaemon.answer_cli(context.daemon, fn _, _ -> {0, "nothing"} end)
    assert run(context) == {:error, :no_api_key_printed}
    assert Stalwart.server().set_up_at == nil
    assert SetUpMailServer.skip?(%{}, %{deployment: context.deployment}) == :run
    assert MailDaemon.left(context.daemon) == []
  end

  test "its login is made for that start, and is nowhere else", context do
    assert run(context) == :ok
    Server.forget_set_up!(Stalwart.server())
    assert run(context) == :ok

    logins =
      for %{body: %{"Env" => env}} <- MailDaemon.containers(context.daemon),
          "STALWART_RECOVERY_ADMIN=" <> login <- env,
          do: login

    assert [first, second] = logins
    assert first != second
    {:ok, inbox} = Password.fetch(context.deployment.id, "inbox")

    # Stalwart refuses the sign-in when the password starts with `_`.
    for password <- [String.replace_prefix(first, "recovery:", ""), inbox],
        do: assert(password =~ ~r/^[a-z2-7]{32}$/)

    assert Homelab.Factory.env_of(context.deployment) == %{}
  end

  test "a setting Stalwart refuses ends it with what the CLI said, and leaves no container",
       context do
    MailDaemon.answer_cli(context.daemon, fn _, _ -> {1, "error: Domain: no such field"} end)

    assert {:error, {:stalwart_cli_failed, "error: Domain: no such field"}} = run(context)
    assert MailDaemon.left(context.daemon) == []
  end

  test "a web admin that is not the pinned one is not used", context do
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 200, "another"))
    assert {:error, {:web_admin_changed, _url, _sha256}} = run(context)

    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 404, ""))
    assert {:error, {:web_admin_not_downloaded, _url, 404}} = run(context)

    assert MailDaemon.containers(context.daemon) == []
  end
end
