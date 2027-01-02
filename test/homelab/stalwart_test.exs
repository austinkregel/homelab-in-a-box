defmodule Homelab.StalwartTest do
  @moduledoc """
  Installing Stalwart against a mocked daemon. The release is planned and enqueued, not run.
  `Homelab.PluteusTest` has what every curated stack does.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Backups, Crypto, CuratedStack, Deployments, MailDaemon, Stalwart, Storage}
  alias Homelab.Deployments.{Deployment, FailedInstall, Releases, SpecBuilder}
  alias Homelab.Deployments.ReleaseSteps.{DeployContainer, SetUpMailServer}
  alias Homelab.Mocks.{DockerClient, Orchestrator}
  alias Homelab.Stalwart.{Password, Roles, Server}

  setup :verify_on_exit!

  setup do
    volumes([])
    daemon = MailDaemon.start()
    MailDaemon.ready_for_mail!("example.test")
    %{daemon: daemon}
  end

  defp volumes(names),
    do: stub(Orchestrator, :list_volumes, fn -> {:ok, Enum.map(names, &%{name: &1})} end)

  @opts %{
    space: %{name: "Mail", slug: "mail"},
    host: "mail.example.test",
    domain: "example.test",
    inbox: "inbox"
  }

  defp install(opts \\ %{}), do: @opts |> Map.merge(opts) |> Stalwart.install()

  defp install! do
    assert {:ok, %{release: release}} = install()
    {Deployments.get_deployment!(release.deployment_id), release}
  end

  defp spec(app) do
    assert {:ok, spec} = SpecBuilder.build(app, acme_ready?: false)
    spec
  end

  test "is one app on the LAN, with the four mail ports on the host and the web admin not" do
    {app, _release} = install!()
    spec = spec(app)

    assert [%{id: id}] = Deployments.list_deployments()
    assert id == app.id
    assert app.domain == "mail.example.test"
    assert app.internal_dns_only
    assert app.app_template.exposure_mode == :private
    assert spec.env == %{}

    assert Enum.sort(for p <- spec.ports, do: {p.external, p.internal}) == [
             {"25", "25"},
             {"465", "465"},
             {"587", "587"},
             {"993", "993"}
           ]
  end

  test "reads its certificate from a volume of its own that it cannot write to, and that is not backed up" do
    {app, _release} = install!()

    assert %{read_only: true, type: "volume"} =
             Enum.find(spec(app).volumes, &(&1.target == "/etc/stalwart-certificate"))

    kept = for %{state: :unprotected, path: path} <- Backups.mount_coverage(app), do: path
    assert Enum.sort(kept) == ["/etc/stalwart", "/var/lib/stalwart"]
  end

  test "keeps a password for the inbox and one for the administrator, encrypted" do
    {app, _release} = install!()

    assert %Server{domain: "example.test", inbox: "inbox", deployment_id: id} = Stalwart.server()
    assert id == app.id

    assert {:ok, inbox} = Password.fetch(app.id, "inbox")
    assert {:ok, admin} = Password.fetch(app.id, "admin")
    assert byte_size(inbox) >= 24 and inbox != admin

    stored = inspect([Repo.all(Deployment), Repo.all(Password)], limit: :infinity)
    refute stored =~ inbox
    refute stored =~ admin

    # What a change of the key encrypts again.
    names = for %{table: "mail_passwords", name: name} <- Crypto.StoredValues.all(), do: name

    assert names == [
             "the password of inbox (deployment #{app.id})",
             "the password of admin (deployment #{app.id})"
           ]
  end

  test "is set up after its image is pulled and before its container is created" do
    {_app, release} = install!()
    types = for step <- Releases.get_release(release.id).steps, do: step.type

    assert position(types, :pull_image) < position(types, :set_up_mail_server)
    assert position(types, :set_up_mail_server) < position(types, :app_container)
    assert position(types, :publish_ingress) < position(types, :copy_mail_certificate)
    assert position(types, :copy_mail_certificate) < position(types, :publish_mail_records)
  end

  defp position(types, type), do: Enum.find_index(types, &(&1 == type))

  describe "one whose set-up did not end" do
    setup do
      {app, release} = install!()
      release |> Ecto.Changeset.change(status: :rollback_failed) |> Repo.update!()
      %{app: app, release: release}
    end

    test "is set up by any later release, before its container is created", %{app: app} do
      for plan <- [&Deployments.redeploy/1, &Deployments.reconverge_release/1] do
        assert {:ok, release} = plan.(app)
        types = for step <- Releases.get_release(release.id).steps, do: step.type
        assert position(types, :pull_image) < position(types, :set_up_mail_server)
        assert position(types, :set_up_mail_server) < position(types, :app_container)
        assert position(types, :publish_ingress) < position(types, :copy_mail_certificate)
        assert position(types, :copy_mail_certificate) < position(types, :publish_mail_records)
        release |> Ecto.Changeset.change(status: :rolled_back) |> Repo.update!()
      end
    end

    test "gets no container without it", %{app: app} do
      stub(Orchestrator, :deploy, fn _spec -> flunk("it was deployed") end)
      {:ok, release} = Deployments.redeploy(app)
      {:ok, release} = Releases.acquire_lease(release, "t", 60)
      step = Enum.find(Releases.get_release(release.id).steps, &(&1.type == :app_container))

      assert {:error, {:spec_build_failed, {:mail_server_not_set_up, _id}}} =
               DeployContainer.run(step, %{deployment: app, release: release, lease_owner: "t"})
    end

    test "loses its helpers before its volumes, which it is no longer set up in",
         %{daemon: daemon} = context do
      Server.set_up!(Stalwart.server(), "API_key")
      left = MailDaemon.leave(daemon, "mail-setup")

      assert FailedInstall.delete_volumes(context.release) == :ok

      assert [{:removed, ^left} | deleted] = MailDaemon.calls(daemon)
      assert length(deleted) == 3
      assert Enum.all?(deleted, &match?({:deleted_volume, "homelab-mail-stalwart-" <> _}, &1))
      assert Stalwart.server().set_up_at == nil
    end
  end

  describe "one that is set up, when a volume of it is deleted in Storage" do
    setup do
      {app, _release} = install!()

      Stalwart.server()
      |> Server.certificate_changeset(%{certificate_name: app.domain})
      |> Repo.update!()

      :ok = Server.set_up!(Stalwart.server(), "API_key")
      volumes = Map.new(SpecBuilder.volumes(app), &{&1.target, &1.source})
      %{app: app, data: volumes[Roles.data_path()], config: volumes[Roles.config_path()]}
    end

    test "is set up again by the next release when it was the one with its mail", context do
      assert Storage.delete_volume(context.data, force: true) == :ok

      assert Stalwart.server().set_up_at == nil
      assert {:error, {:mail_server_not_set_up, _id}} = Stalwart.ready_to_run(context.app)
      assert SetUpMailServer.skip?(%{}, %{deployment: context.app}) == :run
    end

    test "is not when its mail is still there", context do
      assert Storage.delete_volume(context.config, force: true) == :ok
      assert Storage.delete_volume("homelab-other-app-data", force: true) == :ok

      expect(DockerClient, :delete, fn _path, _opts -> {:error, :in_use} end)
      assert {:error, _in_use} = Storage.delete_volume(context.data, force: true)

      assert %DateTime{} = Stalwart.server().set_up_at
    end

    test "is given its certificate again once it is set up, as that volume is cleared too" do
      assert Stalwart.server().certificate_name == nil
    end
  end

  test "backs up every day" do
    {app, _release} = install!()

    assert %{enabled: true, time_of_day: ~T[03:00:00], next_run_at: %DateTime{}} =
             Backups.get_schedule(app.id)
  end

  test "two at once leave one" do
    install!()
    other = insert(:tenant, slug: "other")
    opts = Map.put(@opts, :space, other.id)

    # Both were found free to install.
    assert {:error, %Ecto.Changeset{errors: [singleton: {message, _}]}} =
             CuratedStack.install(Roles, opts)

    assert message =~ "already a mail server"
    assert [_] = Deployments.list_deployments()
  end

  test "goes with its app" do
    {app, _release} = install!()
    Repo.delete!(app)

    assert Stalwart.server() == nil
    assert Repo.all(Password) == []
  end
end
