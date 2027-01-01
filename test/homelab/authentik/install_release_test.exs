defmodule Homelab.Authentik.InstallReleaseTest do
  @moduledoc """
  The release that installs Authentik and sets it up, run by the real `DockerEngine` against
  `Homelab.Test.NetnsDaemon` and `Homelab.Test.FakeAuthentik`. However it fails, nothing is
  left and HIAB has no provider.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{
    Authentik,
    Config,
    CuratedStack,
    Deployments,
    Docker,
    Settings,
    SignInProvider,
    StackDaemon,
    Tenants
  }

  alias Homelab.Authentik.{Roles, SetUp}
  alias Homelab.Deployments.{Deployment, Environment, EnvVar, Release, ReleaseRunner, Releases}
  alias Homelab.Deployments.RouteNetwork
  alias Homelab.Networking.{DnsRecord, Domain}
  alias Homelab.Settings.SystemSetting
  alias Homelab.Test.{FakeAuthentik, NetnsDaemon}

  @volumes [
    "homelab-identity-authentik-data",
    "homelab-identity-authentik-db-var-lib-postgresql-data",
    "homelab-identity-authentik-media"
  ]
  @no_space {:error, {:http_error, 500, "no space"}}

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    StackDaemon.put_env(:orchestrator, Homelab.Orchestrators.DockerEngine)
    StackDaemon.put_env(:docker_client, Homelab.Mocks.DockerClient)
    StackDaemon.put_env(:ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    StackDaemon.put_env(:await_health_interval_ms, 1)
    StackDaemon.put_env(:failed_install_retry_ms, 1)
    StackDaemon.put_env(:set_up_authentik_interval_ms, 1)
    StackDaemon.put_env(:set_up_authentik_patience_ms, 0)

    Settings.set("base_domain", "example.com")
    Settings.set("tls_enforced", "true")

    test = self()
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.DnsProvider, :create_record, fn _zone, _rec -> {:ok, %{id: "rec"}} end)

    stub(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, id ->
      send(test, {:dns_deleted, id})
      :ok
    end)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)
    fake = FakeAuthentik.start()
    %{daemon: daemon, fake: fake, settings: settings()}
  end

  @opts %{
    space: %{name: "Identity", slug: "identity"},
    domain: "id.example.com",
    email: "casey@example.com"
  }

  # The release, and the ids of its apps by role.
  defp install!(fake) do
    assert {:ok, %{release: release}} = Authentik.install(@opts)
    release = Releases.get_release(release.id)

    apps =
      for id <- Releases.deployed_ids(release),
          app = Deployments.get_deployment!(id),
          into: %{},
          do: {String.to_existing_atom(app.app_template.source_id), app}

    {:ok, env} = Environment.values(apps.worker.id)
    FakeAuthentik.put_first_token(fake, env[Roles.first_variables().token])
    {release, apps}
  end

  defp run(release), do: ReleaseRunner.run(release.id, owner: "t")

  defp settings, do: Repo.all(SystemSetting) |> Enum.map(&{&1.key, &1.value}) |> Enum.sort()

  # What the parts made, which goes once HIAB uses it or the install is undone.
  defp kept_for_the_install?,
    do: Enum.any?(settings(), fn {key, _} -> key =~ "auth_provider_install" end)

  # Runs the release, which has to fail, and returns what the operator is told.
  defp fails!(release, context) do
    Phoenix.PubSub.subscribe(Homelab.PubSub, Releases.topic(release.deployment_id))
    assert {:cancel, {:rolled_back, _}} = run(release)
    assert_received {:install_undone, reason}

    assert NetnsDaemon.containers(context.daemon) == []
    assert NetnsDaemon.removed_volumes(context.daemon) |> Enum.uniq() |> Enum.sort() == @volumes

    for schema <- [Deployment, EnvVar, Release, Domain, DnsRecord],
        do: assert(Repo.all(schema) == [])

    assert Tenants.get_tenant_by_slug("identity") == {:error, :not_found}
    assert settings() == context.settings
    assert SignInProvider.current() == nil

    reason
  end

  describe "an install that goes well" do
    test "leaves HIAB with the provider, and its sign-in where it was", context do
      Settings.set("oidc_issuer", "https://before.example.com")
      {release, apps} = install!(context.fake)
      run(release)

      assert Releases.get_release(release.id).status == :running

      assert for(c <- NetnsDaemon.containers(context.daemon), do: c.state) ==
               ~w(running running running)

      assert NetnsDaemon.removed_volumes(context.daemon) == []

      provider = SignInProvider.current()
      assert %{"kind" => "authentik", "version" => "2026.11.1", "sign_in" => "pending"} = provider
      assert provider["deployment_id"] == apps.server.id
      assert provider["access"]["address"] == "https://id.example.com"

      assert [%{"identifier" => "hiab-api", "key" => token}] =
               FakeAuthentik.all(context.fake, "core/tokens")

      assert provider["access"]["token"] == token
      assert provider["emails_verified"]
      assert SignInProvider.redirect_registered?(provider)
      assert is_binary(SignInProvider.admin_password(provider))

      assert Settings.get("oidc_issuer") == "https://before.example.com"
      refute kept_for_the_install?()
    end

    test "knows its client by the issuer Authentik names", context do
      FakeAuthentik.put_issuer_mode(context.fake, "global")
      {release, _apps} = install!(context.fake)
      run(release)

      %{"client" => client} = SignInProvider.current()
      assert client["issuer"] == "https://id.example.com/application/o/homelab-hiab/"
      assert SignInProvider.named_issuer(client) == "https://id.example.com/"
    end

    test "has Traefik ask it inside Docker about every app under the base domain", context do
      {release, _apps} = install!(context.fake)
      run(release)

      assert Config.forward_auth_address() ==
               "http://homelab_identity_authentik:9000/outpost.goauthentik.io/auth/traefik"

      assert [proxy] = FakeAuthentik.all(context.fake, "providers/proxy")
      assert proxy["mode"] == "forward_domain"
      assert proxy["cookie_domain"] == "example.com"
      assert proxy["external_host"] == "https://id.example.com"
      assert SignInProvider.sso_refusal(["app.example.com"]) == nil
    end

    test "deletes the first token after the worker runs without it", context do
      {release, apps} = install!(context.fake)
      first = Map.values(Roles.first_variables())

      assert {:ok, before} = Environment.values(apps.worker.id)
      assert Map.take(before, first) |> map_size() == 3
      assert {:ok, server} = Environment.values(apps.server.id)
      assert Map.take(server, first) == %{}

      test = self()

      NetnsDaemon.on_create(context.daemon, apps.worker.id, fn ->
        NetnsDaemon.on_create(context.daemon, apps.worker.id, fn ->
          {:ok, env} = Environment.values(apps.worker.id)
          send(test, {:second_worker, Map.take(env, first), FakeAuthentik.requests(context.fake)})
        end)
      end)

      run(release)

      assert_received {:second_worker, env, requests}
      assert env == %{}
      deleted = {"DELETE", "/core/tokens/authentik-bootstrap-token/"}
      refute deleted in requests
      assert deleted in FakeAuthentik.requests(context.fake)

      assert FakeAuthentik.all(context.fake, "core/tokens") |> Enum.map(& &1["identifier"]) ==
               ["hiab-api"]
    end

    test "deploys the apps that were on SSO again, so that they ask it", context do
      Settings.set("forward_auth_address", "http://authelia:9091/api/verify")

      app =
        insert(:deployment,
          exposure_mode_override: "sso_protected",
          status: :running,
          external_id: "before"
        )

      {release, _apps} = install!(context.fake)
      run(release)

      assert %Release{} = Releases.active_release_driving(app.id)
    end

    test "waits while Authentik is slow to answer", context do
      StackDaemon.put_env(:set_up_authentik_patience_ms, 60_000)

      for {method, path, outcome} <- [
            {"POST", "/rbac/roles/", 502},
            {"POST", "/propertymappings/provider/scope/", 503},
            {"GET", "/flows/instances/", :timeout},
            {"DELETE", "/core/tokens/authentik-bootstrap-token/", :econnrefused},
            {"POST", "/providers/oauth2/", 502},
            {"GET", "/.well-known/openid-configuration", 503},
            {"PATCH", "/outposts/instances/outpost/", 504}
          ],
          do: FakeAuthentik.fail(context.fake, method, path, outcome, times: 2)

      {release, _apps} = install!(context.fake)
      run(release)

      assert Releases.get_release(release.id).status == :running
      assert [_] = FakeAuthentik.all(context.fake, "providers/oauth2")
      assert [_] = FakeAuthentik.all(context.fake, "providers/proxy")
    end
  end

  # A step whose runner died runs again.
  test "a part that was done already is not done twice", context do
    {release, apps} = install!(context.fake)
    parts = for %{type: :set_up_authentik} = step <- release.steps, do: step
    ctx = %{release: release, deployment: apps.server, lease_owner: nil}
    twice = fn step -> for _ <- 1..2, do: assert({:ok, _} = SetUp.run(step, ctx)) end

    # The worker's container is the release's to replace, so that part is left out.
    for step <- parts, step.resource_handle["part"] != "worker", do: twice.(step)

    assert [_] = FakeAuthentik.all(context.fake, "providers/oauth2")
    assert [_] = FakeAuthentik.all(context.fake, "providers/proxy")
    assert SignInProvider.current()["sign_in"] == "pending"
  end

  describe "nothing is left when" do
    test "an image can't be pulled", context do
      {release, _apps} = install!(context.fake)
      image = Roles.template(:server).image
      NetnsDaemon.fail_pull(context.daemon, image, {:error, {:not_found, image}})

      Phoenix.PubSub.subscribe(Homelab.PubSub, Releases.topic(release.deployment_id))
      assert {:cancel, {:rolled_back, _}} = run(release)
      assert_received {:install_undone, _reason}
      assert NetnsDaemon.containers(context.daemon) == []
      assert Repo.all(Deployment) == []
      assert settings() == context.settings
    end

    for role <- [:db, :worker, :server] do
      test "the #{role} does not start", context do
        {release, apps} = install!(context.fake)
        NetnsDaemon.plan(context.daemon, apps[unquote(role)].id, %{start: @no_space})
        assert fails!(release, context) =~ "no space"
      end
    end

    test "an image can't be pulled, which is said in words", context do
      {release, _apps} = install!(context.fake)
      image = Roles.template(:server).image
      message = "Get \"https://registry.example.com/v2/\": no such host"
      error = {:http_error, 500, %{"message" => message}}
      NetnsDaemon.fail_pull(context.daemon, image, error)

      assert fails!(release, context) ==
               "Authentik was not installed, and its apps and volumes were removed: " <>
                 "#{image} could not be pulled. Docker answered HTTP 500: #{message}"
    end

    test "a container can't be started, which is said in words", context do
      {release, apps} = install!(context.fake)
      NetnsDaemon.plan(context.daemon, apps.db.id, %{start: @no_space})

      assert fails!(release, context) =~
               "removed: Authentik database could not be started. Docker answered HTTP 500: no space"
    end

    test "its address never gets a certificate", context do
      StackDaemon.put_env(:set_up_authentik_address_ms, 1)
      StackDaemon.put_env(:verify_url_interval_ms, 1)
      StackDaemon.put_env(:tls_probe_result, %{"id.example.com" => {:error, :econnrefused}})
      {release, _apps} = install!(context.fake)

      assert fails!(release, context) =~
               "id.example.com did not become reachable: nothing answers over HTTPS"

      assert FakeAuthentik.requests(context.fake) == []
      assert_received {:dns_deleted, "rec"}
    end

    test "the worker does not start the second time", context do
      {release, apps} = install!(context.fake)
      NetnsDaemon.plan(context.daemon, apps.worker.id, %{})
      NetnsDaemon.plan(context.daemon, apps.worker.id, %{start: @no_space})
      assert fails!(release, context) =~ "no space"
    end

    for {part, method, path} <- [
          {"makes HIAB's role", "POST", "/rbac/roles/"},
          {"makes HIAB's account", "POST", "/core/users/service_account/"},
          {"makes HIAB's token", "POST", "/core/tokens/"},
          {"makes the property mapping", "POST", "/propertymappings/provider/scope/"},
          {"is asked for its flows", "GET", "/flows/instances/"},
          {"is asked for its settings", "GET", "/admin/settings/"},
          {"deletes the first token", "DELETE", "/core/tokens/authentik-bootstrap-token/"},
          {"makes HIAB's client", "POST", "/providers/oauth2/"},
          {"makes the client's application", "POST", "/core/applications/"},
          {"is asked which issuer the client has", "GET", "/.well-known/openid-configuration"},
          {"makes the forward-auth provider", "POST", "/providers/proxy/"},
          {"puts it on the outpost", "PATCH", "/outposts/instances/outpost/"}
        ],
        {how, outcome, said} <- [
          {"is down", :econnrefused, "Authentik can't be reached"},
          {"does not answer", :timeout, "it did not answer in time"},
          {"refuses", 403, "Authentik answered HTTP 403"}
        ] do
      test "Authentik #{how} when it #{part}", context do
        {release, _apps} = install!(context.fake)
        FakeAuthentik.fail(context.fake, unquote(method), unquote(path), unquote(outcome))

        reason = fails!(release, context)
        assert reason =~ "Authentik was not installed"
        assert reason =~ unquote(said)
      end
    end

    test "somebody links a provider before it is done", context do
      {release, apps} = install!(context.fake)
      client = %{"issuer" => "i", "client_id" => "c", "client_secret" => "s"}
      other = %{"kind" => "authentik", "client" => client, "forward_auth" => %{}}

      NetnsDaemon.on_create(context.daemon, apps.server.id, fn ->
        :ok = SignInProvider.use_provider(other)
      end)

      assert {:cancel, {:rolled_back, reason}} = run(release)
      assert reason =~ "HIAB has a sign-in provider already"
      assert SignInProvider.current() == Map.put(other, "sign_in", "pending")
      assert NetnsDaemon.containers(context.daemon) == []
      refute kept_for_the_install?()
    end
  end

  describe "two at once" do
    @other %{
      space: %{name: "Login", slug: "login"},
      domain: "login.example.com",
      email: "casey@example.com"
    }

    # Both have seen that none is being installed. The first is at the daemon when the second
    # one starts its release.
    test "the second to start its release is refused, and leaves nothing" do
      test = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

        "/networks/" <> _, _opts ->
          {:ok, %{"Driver" => "bridge"}}

        "/volumes", _opts ->
          unless Process.put(:asked_before, true),
            do: send(test, {:other, Authentik.install(@other)})

          {:ok, %{"Volumes" => []}}

        path, _opts ->
          {:error, {:not_found, path}}
      end)

      assert Authentik.install(@opts) == {:error, :installing}
      assert_received {:other, {:ok, %{release: other}}}

      assert [%Release{id: id}] = Repo.all(Release)
      assert id == other.id
      assert length(Repo.all(Deployment)) == 3
      assert Tenants.get_tenant_by_slug("identity") == {:error, :not_found}
      assert {:ok, _} = Tenants.get_tenant_by_slug("login")
    end

    test "one that is rolled back leaves what the other has made", context do
      {release, apps} = install!(context.fake)
      ctx = %{release: release, deployment: apps.server, lease_owner: nil}

      step = fn part ->
        Enum.find(release.steps, &(&1.resource_handle["part"] == part))
      end

      for part <- ~w(address access), do: assert({:ok, _} = SetUp.run(step.(part), ctx))

      other = insert(:deployment, domain: "login.example.com")
      assert SetUp.compensate(step.("access"), %{ctx | deployment: other}) == :ok

      for part <- ~w(first_token client forward_auth use),
          do: assert({:ok, _} = SetUp.run(step.(part), ctx))

      assert SetUp.compensate(step.("use"), %{ctx | deployment: other}) == :ok
      assert SignInProvider.current()["deployment_id"] == apps.server.id
      refute kept_for_the_install?()
    end
  end

  test "says why the last one failed", context do
    assert Authentik.last_failure() == nil
    {release, _apps} = install!(context.fake)
    FakeAuthentik.fail(context.fake, "POST", "/rbac/roles/", 403)
    reason = fails!(release, context)
    assert Authentik.last_failure() == reason
  end

  describe "the network of the space it makes" do
    @network "homelab_tenant_identity"

    setup %{daemon: daemon} do
      NetnsDaemon.without_networks(daemon)
      NetnsDaemon.put_container(daemon, "traefik", "homelab-traefik", ["homelab"])
    end

    defp failed!(release, fake) do
      FakeAuthentik.fail(fake, "POST", "/providers/oauth2/", 403)
      assert {:cancel, {:rolled_back, _}} = run(release)
    end

    test "goes with an install that fails, though Traefik is on it", context do
      {release, _apps} = install!(context.fake)
      assert is_map_key(NetnsDaemon.made_networks(context.daemon), @network)

      {:ok, _} =
        Docker.Client.post("/networks/#{@network}/connect", %{"Container" => "homelab-traefik"})

      failed!(release, context.fake)
      refute is_map_key(NetnsDaemon.made_networks(context.daemon), @network)
      assert NetnsDaemon.named(context.daemon, "homelab-traefik").state == "running"
    end

    # What the step that made it can't remove yet, for its container is still stopping.
    test "goes with the networks its apps have with Traefik", context do
      {release, apps} = install!(context.fake)
      network = RouteNetwork.name(apps.server)
      test = self()

      NetnsDaemon.on_create(context.daemon, apps.server.id, fn ->
        send(test, {:networks, NetnsDaemon.made_networks(context.daemon)})
        NetnsDaemon.busy_network(context.daemon, network, 2)
      end)

      failed!(release, context.fake)
      assert_received {:networks, %{^network => _subnet}}
      assert NetnsDaemon.made_networks(context.daemon) == %{}
    end

    test "stays when it was there before", context do
      NetnsDaemon.make_network(context.daemon, @network)
      {release, _apps} = install!(context.fake)
      failed!(release, context.fake)
      assert is_map_key(NetnsDaemon.made_networks(context.daemon), @network)
    end

    test "stays when a container of somebody else is on it", context do
      {release, _apps} = install!(context.fake)
      NetnsDaemon.put_container(context.daemon, "theirs", "somebody-elses", [@network])
      failed!(release, context.fake)
      assert is_map_key(NetnsDaemon.made_networks(context.daemon), @network)
      assert Repo.all(Release) == []
    end

    test "stays when another app is in the space by now", context do
      {release, apps} = install!(context.fake)
      insert(:deployment, tenant: apps.server.tenant)
      failed!(release, context.fake)
      assert is_map_key(NetnsDaemon.made_networks(context.daemon), @network)
    end

    test "goes with an install that is refused before it starts", context do
      {_release, _apps} = install!(context.fake)

      assert {:error, %Ecto.Changeset{}} =
               CuratedStack.install(Roles, %{
                 @opts
                 | space: %{name: "Other", slug: "other"},
                   domain: "id2.example.com"
               })

      refute is_map_key(NetnsDaemon.made_networks(context.daemon), "homelab_tenant_other")
      assert is_map_key(NetnsDaemon.made_networks(context.daemon), @network)
    end
  end

  test "can be tried again after it failed", context do
    {release, _apps} = install!(context.fake)
    FakeAuthentik.fail(context.fake, "POST", "/providers/oauth2/", 403)
    fails!(release, context)

    # A new install is a new Authentik.
    {release, _apps} = install!(FakeAuthentik.start())
    run(release)
    assert Releases.get_release(release.id).status == :running
  end
end
