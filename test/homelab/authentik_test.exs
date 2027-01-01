defmodule Homelab.AuthentikTest do
  @moduledoc """
  Installing Authentik against a mocked daemon: what it is asked, when it is refused, and
  what its apps are given. `Homelab.Authentik.InstallReleaseTest` runs the release.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Authentik, Backups, Deployments, Infrastructure, RefusedSettingWrites, Settings}
  alias Homelab.Authentik.{Install, Roles}
  alias Homelab.Deployments.{Deployment, Environment, EnvVar, Release, Releases, SpecBuilder}
  alias Homelab.Mocks.{DockerClient, Orchestrator}
  alias Homelab.{SignInProvider, StackDaemon}

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    stub(Orchestrator, :list_volumes, fn -> {:ok, []} end)

    stub(DockerClient, :get, fn
      "/info", _ -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      "/networks/" <> _, _ -> {:ok, %{"Driver" => "bridge"}}
      path, _ -> {:error, {:not_found, path}}
    end)

    Settings.set("base_domain", "example.com")
    Settings.set("tls_enforced", "true")
    :ok
  end

  @answers %{"space" => "new", "domain" => "id.example.com", "email" => "casey@example.com"}

  defp install!(answers \\ %{}) do
    assert {:ok, %{release: release, space: space}} = Install.run(Map.merge(@answers, answers))

    apps =
      for d <- Deployments.list_deployments(),
          d.tenant_id == space.id,
          into: %{},
          do: {String.to_existing_atom(d.app_template.source_id), d}

    {apps, Releases.get_release(release.id), space}
  end

  # HTTPS stays enforced from the certificate of the domain before.
  defp without_certificate,
    do: StackDaemon.put_env(:tls_probe_result, %{"example.com" => :self_signed})

  defp spec(app) do
    assert {:ok, spec} =
             app.id |> Deployments.get_deployment!() |> SpecBuilder.build(acme_ready?: false)

    spec
  end

  describe "what is asked" do
    defp errors(answers) do
      changeset =
        Install.changeset(
          Install.new(),
          Map.merge(@answers, answers),
          SignInProvider.certificates()
        )

      assert changeset.valid? == (errors_on(changeset) == %{})
      errors_on(changeset)
    end

    test "has a new space and a free address suggested" do
      insert(:deployment, domain: "id.example.com")
      assert %{space: "new", domain: "id-2.example.com", email: nil} = Install.new()
      assert {"New space: Identity", "new"} = hd(Install.space_options())
    end

    test "is refused with an address that is taken, no hostname, or not under the base domain" do
      insert(:deployment, domain: "taken.example.com")
      assert errors(%{}) == %{}

      for domain <- ["", "id", "taken.example.com", "example.com", "id.example.org"],
          do: assert(%{domain: [_ | _]} = errors(%{"domain" => domain}), domain)

      assert errors(%{"domain" => "id.example.org"}).domain == ["has to be under example.com"]
    end

    test "is refused without an email address" do
      for email <- ["", "casey", "casey@example", "casey@example.com,sam@example.com@x"],
          do: assert(%{email: [_]} = errors(%{"email" => email}), email)
    end
  end

  describe "the address certificates are registered with" do
    test "is not asked while HIAB has certificates, or has one" do
      refute Install.asks_acme_email?(SignInProvider.certificates())

      without_certificate()
      assert Install.asks_acme_email?(SignInProvider.certificates())

      {:ok, _} = Infrastructure.put_acme_email("casey@example.com")
      refute Install.asks_acme_email?(SignInProvider.certificates())
    end

    test "is not asked before HTTPS is enforced, when there is a certificate already" do
      Settings.set("tls_enforced", "false")
      assert SignInProvider.certificates() == {:ok, :there}
      {apps, _, _} = install!()
      assert apps.server
    end

    test "is HIAB's from the install on" do
      without_certificate()
      assert %{acme_email: ["can't be blank"]} = errors(%{})

      assert {:error, changeset} = Install.run(Map.put(@answers, "acme_email", "casey"))
      assert errors_on(changeset) == %{acme_email: ["is not an email address"]}
      assert Repo.all(Deployment) == []

      Settings.set("acme_dns_api_token", "cf-token")
      install!(%{"acme_email" => "casey@example.com"})
      assert Infrastructure.acme_email() == "casey@example.com"
    end

    test "says which setting was refused" do
      without_certificate()
      RefusedSettingWrites.refuse!([Infrastructure.acme_email_setting()])
      answers = Map.put(@answers, "acme_email", "casey@example.com")

      assert {:error, reason} = Install.run(answers)
      assert Install.describe(reason) =~ "#{Infrastructure.acme_email_setting()} was refused"
      assert Repo.all(Deployment) == []
    end
  end

  describe "is refused, with a sentence," do
    defp refused(reason_start) do
      assert {:error, reason} = Install.run(@answers)
      assert Install.describe(reason) =~ reason_start
      for schema <- [Deployment, EnvVar, Release], do: assert(Repo.all(schema) == [])
    end

    test "while there is a provider" do
      client = %{"issuer" => "i", "client_id" => "c", "client_secret" => "s"}

      :ok =
        SignInProvider.use_provider(%{
          "kind" => "authentik",
          "client" => client,
          "forward_auth" => %{}
        })

      refused("HIAB has a sign-in provider already")
    end

    test "without a Cloudflare token, so that there is no certificate" do
      without_certificate()
      {:ok, _} = Infrastructure.put_acme_email("casey@example.com")
      refused("HIAB has no Cloudflare token, so it can't get a certificate.")
    end

    test "while the base domain is not in DNS, so that there is no certificate" do
      without_certificate()
      Settings.set("acme_dns_api_token", "cf-token")
      {:ok, _} = Infrastructure.put_acme_email("casey@example.com")
      StackDaemon.put_env(:dns_readiness_check, false)
      refused("HIAB can't get a certificate yet: example.com is not in DNS.")
    end

    test "over the volumes of an earlier one" do
      name = "homelab-identity-authentik-db-var-lib-postgresql-data"
      stub(Orchestrator, :list_volumes, fn -> {:ok, [%{name: name}]} end)
      refused("An earlier Authentik left volumes")
    end

    test "while Docker does not answer" do
      stub(Orchestrator, :list_volumes, fn -> {:error, {:connection_error, :econnrefused}} end)
      refused("")
    end

    test "while one is being installed" do
      {_apps, release, _space} = install!()
      assert Authentik.installing().id == release.id

      again = Map.put(@answers, "domain", "other.example.com")
      assert {:error, :installing} = Install.run(again)
      assert Install.describe(:installing) =~ "being installed already"
    end
  end

  test "installs a database, a worker and a server, in that order, and sets them up" do
    {apps, release, space} = install!()
    assert space.name == "Identity"
    assert release.deployment_id == apps.server.id

    steps = for s <- Enum.sort_by(release.steps, & &1.position), do: {s.type, s.resource_handle}

    assert for({:dependency_container, handle} <- steps, do: handle["deployment_id"]) ==
             [apps.db.id, apps.worker.id]

    assert for({:set_up_authentik, handle} <- steps, do: handle["part"]) ==
             ~w(address access worker first_token client forward_auth use)

    assert for({:await_health, handle} <- steps, uniq: true, do: handle["timeout_ms"]) ==
             [600_000]

    # The address is the first thing that needs the route, and only the check that rolls
    # nothing back comes after.
    types = Enum.map(steps, &elem(&1, 0))

    assert Enum.find_index(types, &(&1 == :publish_ingress)) <
             Enum.find_index(types, &(&1 == :set_up_authentik))

    assert List.last(types) == :verify_public_url
  end

  test "only the server has an address, and no app has a host port" do
    {apps, _, _} = install!()

    for {role, app} <- apps do
      spec = spec(app)
      assert {role, spec.ports} == {role, []}
      assert spec.network == "homelab_tenant_identity"
      assert app.domain == if(role == :server, do: "id.example.com")
      assert app.app_template.exposure_mode == if(role == :server, do: :public, else: :service)
    end

    assert spec(apps.worker).command == ["worker"]
    assert spec(apps.server).command == ["server"]
    assert spec(apps.server).image == spec(apps.worker).image
  end

  test "server and worker have the same key and database, and only the worker the first token" do
    {apps, _, _} = install!()
    {db, worker, server} = {spec(apps.db).env, spec(apps.worker).env, spec(apps.server).env}

    assert server["AUTHENTIK_WEB__BASE_URL"] == "https://id.example.com"
    assert server["AUTHENTIK_POSTGRESQL__HOST"] == "homelab_identity_authentik-db"
    assert server["AUTHENTIK_POSTGRESQL__PASSWORD"] == db["POSTGRES_PASSWORD"]

    first = Roles.first_variables()
    assert Map.drop(worker, Map.values(first)) == server
    assert worker[first.email] == "casey@example.com"
    for key <- [first.password, first.token], do: assert(worker[key] =~ ~r/\A[0-9a-f]{24,}\z/)
  end

  test "the secrets are stored encrypted" do
    {apps, release, _} = install!()

    secrets =
      for {_, app} <- apps,
          env = env_of(app),
          key <- Environment.secret_keys(app),
          do: env[key]

    assert length(secrets) == 7
    stored = inspect([Repo.all(Deployment), Repo.all(EnvVar), release], limit: :infinity)
    for secret <- secrets, do: refute(stored =~ secret)
  end

  test "the worker has the server's files, and the backups have them once" do
    {apps, _, _} = install!()
    sources = fn app -> Map.new(SpecBuilder.volumes(app), &{&1.target, &1.source}) end

    assert sources.(apps.worker) == sources.(apps.server)
    assert Map.keys(sources.(apps.server)) == ["/data", "/media"]

    kept = fn app ->
      for %{state: :unprotected, path: path} <- Backups.mount_coverage(app), do: path
    end

    assert kept.(apps.db) == ["/var/lib/postgresql/data"]
    assert Enum.sort(kept.(apps.server)) == ["/data", "/media"]
    assert kept.(apps.worker) == []
  end
end
