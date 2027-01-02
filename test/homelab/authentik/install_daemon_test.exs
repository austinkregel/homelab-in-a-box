defmodule Homelab.Authentik.InstallDaemonTest do
  @moduledoc """
  Installs Authentik's own images on a real daemon (`:integration`; see `Homelab.LiveStack`),
  behind a Traefik with HIAB's provider settings, and signs in there.
  """

  use Homelab.DataCase, async: false

  import Homelab.Factory

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 900_000

  import Homelab.LiveApp
  import Homelab.LiveStack
  import Mox, only: [set_mox_global: 1]

  alias Homelab.{Authentik, LiveBrowser, Repo, Settings, SignInProvider, StackDaemon}
  alias Homelab.Authentik.Roles
  alias Homelab.Deployments.{Deployment, ReleaseRunner, SpecBuilder}
  alias Homelab.Docker.Network
  alias Homelab.SwarmTestDaemon

  @space "authentiktest"
  @base "lab.example.test"
  @domain "id.#{@base}"
  @app "whoami.#{@base}"
  @whoami "traefik/whoami:v1.11"

  setup :set_mox_global

  setup do
    start!(@space)
    for role <- Roles.all(), do: SwarmTestDaemon.pull!(Roles.template(role).image)
    without_ingress_or_dns!()
    Settings.set("base_domain", @base)
    Settings.set("tls_enforced", "true")
    :ok
  end

  defp install! do
    assert {:ok, %{release: release}} =
             Authentik.install(%{
               space: %{name: "Authentik test", slug: @space},
               domain: @domain,
               email: "casey@example.test"
             })

    release
  end

  test "people sign in there to HIAB, and once for the apps on SSO" do
    start_traefik!()
    browser = LiveBrowser.start!()
    LiveBrowser.asks_the_provider!(browser)

    release = run!(install!())

    provider = SignInProvider.current()
    assert provider["sign_in"] == "pending"
    assert provider["version"] == Roles.version()
    server = Repo.get!(Deployment, provider["deployment_id"])
    assert health(server) == "healthy"
    assert published_ports(server) == []

    first_token_is_gone!(browser, release)

    password = SignInProvider.admin_password(provider)
    signs_in_to_hiab!(browser, provider["client"], password)
    passes_forward_auth!(browser, password)

    # A client HIAB made is gone with the link, and so is the forward auth.
    assert :ok = SignInProvider.unlink()

    assert %{"status" => 404} =
             LiveBrowser.ask!(
               browser,
               "GET",
               provider["client"]["issuer"] <> ".well-known/openid-configuration",
               %{}
             )
  end

  test "an install that fails leaves no app, container, volume, network or space" do
    release = install!()
    assert {:ok, space} = Homelab.Tenants.get_tenant_by_slug(@space)
    network = SpecBuilder.tenant_network(space)
    assert Network.exists?(network) == {:ok, true}

    StackDaemon.put_env(:tls_probe_result, :self_signed)
    StackDaemon.put_env(:set_up_authentik_address_ms, 0)
    assert {:cancel, {:rolled_back, reason}} = ReleaseRunner.run(release.id, owner: "t")
    assert reason =~ "#{@domain} did not become reachable"

    # A Swarm manager still lists it for a moment after it has answered that it is removed.
    assert eventually(fn -> Network.exists?(network) end, &(&1 == {:ok, false}), 30)
    assert Repo.all(Deployment) == []
    assert Homelab.Tenants.get_tenant_by_slug(@space) == {:error, :not_found}
    assert SignInProvider.current() == nil
    assert named("/containers/json?all=true&", "homelab_#{@space}_") == []
    assert %{"Volumes" => volumes} = named("/volumes?", "homelab-#{@space}-")
    assert volumes in [nil, []]
  end

  # Neither the worker that runs now nor Authentik has it, and HIAB's own token works.
  defp first_token_is_gone!(browser, release) do
    worker =
      Repo.get!(
        Deployment,
        Enum.find_value(release.steps, &(&1.resource_handle["worker_id"] || nil))
      )

    for variable <- Map.values(Roles.first_variables()),
        do: assert({_not_set, ""} = exec!(worker, ["printenv", variable]))

    tokens = fn token ->
      LiveBrowser.ask!(browser, "GET", "https://#{@domain}/api/v3/core/tokens/", %{
        "Authorization" => "Bearer #{token}"
      })
    end

    own = tokens.(SignInProvider.current()["access"]["token"])
    assert own["status"] == 200

    assert for(%{"identifier" => name} <- Jason.decode!(own["body"])["results"], do: name) ==
             ["hiab-api"]
  end

  # The code flow as `HomelabWeb.AuthController` does it.
  defp signs_in_to_hiab!(browser, client, password) do
    %{"issuer" => issuer, "client_id" => id, "client_secret" => secret} = client

    %{"status" => 200, "body" => document} =
      LiveBrowser.ask!(browser, "GET", issuer <> ".well-known/openid-configuration", %{})

    document = Jason.decode!(document)
    redirect = SignInProvider.redirect_uri()

    query =
      URI.encode_query(
        response_type: "code",
        client_id: id,
        redirect_uri: redirect,
        scope: "openid email profile",
        state: "here"
      )

    [%{"url" => url}] =
      LiveBrowser.open!(
        browser,
        [document["authorization_endpoint"] <> "?" <> query],
        "akadmin",
        password,
        redirect
      )

    assert %{"code" => code, "state" => "here"} = URI.decode_query(URI.parse(url).query)

    form =
      URI.encode_query(
        grant_type: "authorization_code",
        code: code,
        redirect_uri: redirect,
        client_id: id,
        client_secret: secret
      )

    answer =
      LiveBrowser.ask!(
        browser,
        "POST",
        document["token_endpoint"],
        %{"Content-Type" => "application/x-www-form-urlencoded"},
        form
      )

    assert %{"access_token" => token} = Jason.decode!(answer["body"])

    answer =
      LiveBrowser.ask!(browser, "GET", document["userinfo_endpoint"], %{
        "Authorization" => "Bearer #{token}"
      })

    assert %{"email" => "casey@example.test", "email_verified" => true, "sub" => _} =
             Jason.decode!(answer["body"])
  end

  defp passes_forward_auth!(browser, password) do
    SwarmTestDaemon.pull!(@whoami)
    assert {:ok, space} = Homelab.Tenants.get_tenant_by_slug(@space)

    for name <- ["whoami", "another"] do
      insert(:deployment,
        tenant: space,
        domain: "#{name}.#{@base}",
        exposure_mode_override: "sso_protected",
        app_template:
          insert(:app_template,
            slug: name,
            image: @whoami,
            default_env: %{},
            volumes: [],
            ports: [%{"internal" => 80, "role" => "web", "published" => false}],
            health_check: %{}
          )
      )
      |> deploy!()
    end

    # The embedded outpost reads its providers again some moments after a change.
    assert eventually(
             fn ->
               LiveBrowser.ask!(browser, "GET", "https://#{@app}/", %{"Accept" => "text/html"})
             end,
             &(&1["status"] == 302)
           )

    [first, second] =
      LiveBrowser.open!(
        browser,
        ["https://#{@app}/page", "https://another.#{@base}/"],
        "akadmin",
        password
      )

    assert {first["url"], first["status"]} == {"https://#{@app}/page", 200}
    assert first["body"] =~ "X-Authentik-Email: casey@example.test"
    assert Enum.any?(first["visited"], &String.starts_with?(&1, "https://#{@domain}/"))

    assert {second["url"], second["status"]} == {"https://another.#{@base}/", 200}
    assert second["body"] =~ "X-Authentik-Email: casey@example.test"
  end
end
