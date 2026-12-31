defmodule Homelab.ComputeAgent.InstallDaemonTest do
  @moduledoc """
  Installs compute-agent-server's own image on a real daemon (`:integration`; see
  `Homelab.LiveApp`), and connects a real compute-agent to it through Traefik.
  """

  use Homelab.DataCase, async: false

  import Homelab.Factory, only: [env_of: 1]

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 600_000

  import Homelab.LiveApp
  import Homelab.LiveStack
  import Mox, only: [set_mox_global: 1]

  alias Homelab.{Backups, BackupTarget, ComputeAgent, Deployments, StackDaemon, SwarmTestDaemon}
  alias Homelab.ComputeAgent.Roles
  alias Homelab.Deployments.{Environment, RouteNetwork}
  alias Homelab.Docker.{Client, HelperContainer}

  @space "agenttest"
  @network "homelab_tenant_#{@space}"
  @domain "fleet.example.test"
  @agent "ghcr.io/austinkregel/compute-agent:v0.0.62"

  setup :set_mox_global

  setup do
    start!(@space)
    for image <- [Roles.template(:server).image, @agent], do: SwarmTestDaemon.pull!(image)
    without_ingress_or_dns!()
    :ok
  end

  test "runs behind Traefik, takes an agent, and keeps its records and secrets" do
    start_traefik!([@domain])

    assert {:ok, %{release: release}} =
             ComputeAgent.install(%{
               space: %{name: "Agent test", slug: @space},
               domain: @domain,
               oidc_issuer: issuer(),
               oidc_client_id: "7",
               oidc_client_secret: "shh",
               admin_permission: "delete",
               agent_token: nil
             })

    idp = start_idp!(@network)

    assert {:ok, _} =
             Client.post("/networks/#{ingress()}/connect", %{"Container" => idp})

    run!(release)
    app = Deployments.get_deployment!(release.deployment_id)

    assert health(app) == "healthy"
    assert published_ports(app) == []
    assert Enum.sort(networks(app)) == Enum.sort([@network, RouteNetwork.name(app)])
    assert log(app) =~ ~s("config":"environment")

    assert eventually(fn -> location(idp, "/") end, &(&1 == "302 /auth/login"))
    assert "302 " <> sign_in = location(idp, "/auth/login")
    assert sign_in =~ "#{issuer()}/authorize?"
    query = sign_in |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["redirect_uri"] == "https://#{@domain}/auth/callback"
    assert query["scope"] == "openid profile email"

    start_agent!("hiabtest-agent", env_of(app)["AUTH_TOKEN"])
    start_agent!("hiabtest-stranger", "another-token")
    assert eventually(fn -> log(app) end, &(&1 =~ "agent auth: validation failed"))
    assert eventually(fn -> log(app) end, &connected?(&1, "hiabtest-agent"))
    refute connected?(log(app), "hiabtest-stranger")

    keeps_its_records!(app)
  end

  defp keeps_its_records!(app) do
    records = fn -> audit(app) |> String.split("\n", trim: true) end
    before = records.()
    assert Enum.any?(before, &(&1 =~ "hiabtest-agent"))

    # HIAB backs up only to a folder that is mounted into its container, when it has one.
    StackDaemon.in_container(false)
    BackupTarget.configure_local(compression: "gzip", daemon: false)
    job = Homelab.Factory.insert(:backup_job, deployment: app)
    assert {:ok, job} = Backups.execute_backup(job)
    assert {job.status, job.error_message} == {:completed, nil}
    assert Enum.map(job.manifest["mounts"], & &1["path"]) == ["/app/data"]

    # A replaced secret reaches the container with the next deploy, and the records stay.
    assert :ok = Environment.put_platform(app.id, "OIDC_CLIENT_SECRET", "rotated")
    assert {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(app.id))
    run!(release)
    assert health(app) == "healthy"
    assert "OIDC_CLIENT_SECRET=rotated" in inspect!(app)["Config"]["Env"]
    assert List.starts_with?(records.(), before)
  end

  defp connected?(log, client) do
    log
    |> String.split("\n")
    |> Enum.any?(&(&1 =~ "agent connected" and &1 =~ client))
  end

  defp start_agent!(name, token) do
    start_container!(name, %{
      "Image" => @agent,
      "Env" => [
        "SERVER_URL=wss://#{@domain}",
        "AUTH_TOKEN=#{token}",
        "CLIENT_ID=#{name}",
        # Traefik has no certificate for the address here.
        "AGENT_SKIP_TLS_VERIFY=true"
      ],
      "HostConfig" => %{"NetworkMode" => ingress()}
    })
  end

  # The server's image has no shell to read the file with.
  defp audit(app) do
    %{"Mounts" => mounts} = inspect!(app)
    assert %{"Name" => volume} = Enum.find(mounts, &(&1["Destination"] == "/app/data"))
    url = String.replace_prefix(System.fetch_env!("HOMELAB_TEST_DOCKER_URL"), "http://", "tcp://")

    {output, status} =
      System.cmd(
        "docker",
        ~w(-H #{url} run --rm -v #{volume}:/data:ro) ++
          [HelperContainer.image(), "cat", "/data/audit.jsonl"],
        stderr_to_stdout: true
      )

    assert status == 0, output
    output
  end

  # The status and the redirect of `https://<domain><path>`, asked of Traefik.
  defp location(idp, path) do
    script = """
    import http.client, ssl
    c = http.client.HTTPSConnection("#{@domain}", context=ssl._create_unverified_context())
    c.request("GET", "#{path}", headers={"Accept": "text/html"})
    r = c.getresponse()
    print(r.status, r.getheader("Location") or "")
    """

    {_, answer} = exec!(idp, ["python", "-c", script])
    answer
  end
end
