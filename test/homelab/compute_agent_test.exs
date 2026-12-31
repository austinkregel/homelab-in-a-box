defmodule Homelab.ComputeAgentTest do
  @moduledoc """
  Installing compute-agent-server against a mocked daemon. The release is planned and
  enqueued, not run. `Homelab.PluteusTest` has what every curated stack does.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Backups, ComputeAgent, Deployments}
  alias Homelab.Deployments.{Deployment, Environment, EnvVar, SpecBuilder}
  alias Homelab.Mocks.{DockerClient, Orchestrator}

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    volumes([])

    stub(DockerClient, :get, fn
      "/info", _ -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      "/networks/" <> _, _ -> {:ok, %{"Driver" => "bridge"}}
      path, _ -> {:error, {:not_found, path}}
    end)

    :ok
  end

  defp volumes(names),
    do: stub(Orchestrator, :list_volumes, fn -> {:ok, Enum.map(names, &%{name: &1})} end)

  @opts %{
    space: %{name: "Fleet", slug: "fleet"},
    domain: "fleet.example.test",
    oidc_issuer: "https://login.example.test/",
    oidc_client_id: "7",
    oidc_client_secret: "from-the-provider",
    admin_permission: "delete",
    agent_token: nil
  }

  defp install(opts), do: @opts |> Map.merge(opts) |> ComputeAgent.install()

  defp install!(opts \\ %{}) do
    assert {:ok, %{release: release}} = install(opts)
    Deployments.get_deployment!(release.deployment_id)
  end

  defp spec(app) do
    assert {:ok, spec} = SpecBuilder.build(app, acme_ready?: false)
    spec
  end

  test "is one app with an address, no host port and no sign-in of HIAB's" do
    app = install!()
    spec = spec(app)

    assert [%{id: id}] = Deployments.list_deployments()
    assert id == app.id
    assert app.domain == "fleet.example.test"
    assert app.restart_policy_override == "unless-stopped"
    assert app.app_template.exposure_mode == :public
    refute app.app_template.auth_integration
    assert spec.ports == []
    assert spec.network == "homelab_tenant_fleet"
    # The image has no shell for a `CMD-SHELL`.
    assert ["CMD", "/app/compute-agent-server", "--healthcheck"] = spec.health_check["Test"]
  end

  test "gets every setting from its environment" do
    env = spec(install!()).env

    assert %{
             "PORT" => "8443",
             "SERVER_URL" => "https://fleet.example.test",
             "OIDC_ENABLED" => "true",
             "OIDC_ISSUER" => "https://login.example.test/",
             "OIDC_CLIENT_ID" => "7",
             "OIDC_CLIENT_SECRET" => "from-the-provider",
             "OIDC_BASE_URL" => "https://fleet.example.test",
             "OIDC_REDIRECT_URI" => "https://fleet.example.test/auth/callback",
             "OIDC_PERMISSIONS_ENDPOINT" => "https://login.example.test/api/client-permissions",
             "OIDC_ADMIN_PERMISSION" => "delete",
             "OIDC_REQUIRE_ENTITLEMENT" => "true"
           } = env

    refute Map.has_key?(env, "INSECURE_ALLOW_UNAUTHENTICATED")
  end

  test "keeps what it writes on the volume that is backed up" do
    app = install!()
    env = spec(app).env

    for key <- ~w(AUDIT_LOG_FILE EXEC_ALLOWLIST_STATE_PATH LOG_FILE),
        do: assert(env[key] =~ ~r{\A/app/data/[^/]+\z}, key)

    kept = for %{state: :unprotected, path: path} <- Backups.mount_coverage(app), do: path
    assert kept == ["/app/data"]
  end

  test "the client secret and the agents' token are secret, and what is no credential is not" do
    app = install!()
    rows = Map.new(Environment.rows(app), &{&1.key, &1})

    for key <- ~w(OIDC_CLIENT_SECRET AUTH_TOKEN),
        do: assert(%{secret: true, value: nil, from: :platform} = rows[key])

    assert %{secret: false, value: "7", from: :platform} = rows["OIDC_CLIENT_ID"]

    assert %{"OIDC_CLIENT_SECRET" => "from-the-provider", "AUTH_TOKEN" => token} = env_of(app)
    assert byte_size(token) >= 24

    stored = inspect([Repo.all(Deployment), Repo.all(EnvVar)], limit: :infinity)
    refute stored =~ "from-the-provider"
    refute stored =~ token
  end

  test "makes a token for each install, or takes the one the agents have" do
    first = install!()
    second = install!(%{space: insert(:tenant).id, domain: "b.example.test"})

    third =
      install!(%{space: insert(:tenant).id, domain: "c.example.test", agent_token: "they-have"})

    refute env_of(first)["AUTH_TOKEN"] == env_of(second)["AUTH_TOKEN"]
    assert env_of(third)["AUTH_TOKEN"] == "they-have"
  end

  test "is refused in a space that has it, and over the volumes of an earlier one" do
    app = install!()

    assert install(%{space: app.tenant_id, domain: "b.example.test"}) ==
             {:error, :stack_in_space}

    volume = "homelab-other-compute-agent-server-app-data"
    volumes([volume])
    other = insert(:tenant, slug: "other")

    assert install(%{space: other.id, domain: "b.example.test"}) ==
             {:error, {:volumes_exist, [volume]}}

    assert Enum.map(ComputeAgent.spaces(), & &1.slug) == ["fleet"]
  end
end
