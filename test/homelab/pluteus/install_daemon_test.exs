defmodule Homelab.Pluteus.InstallDaemonTest do
  @moduledoc """
  Installs Pluteus's own images on a real daemon (`:integration`; see `Homelab.LiveStack`),
  behind a Traefik with HIAB's provider settings and a stand-in for the identity provider.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 600_000

  import Homelab.LiveStack
  import Mox, only: [set_mox_global: 1, stub: 3]

  alias Homelab.{Backups, BackupTarget, Deployments, Infrastructure, Pluteus, Repo}
  alias Homelab.Deployments.{Deployment, ReleaseRunner, Releases}
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Pluteus.Roles
  alias Homelab.{StackDaemon, SwarmTestDaemon}

  @space "pluteustest"
  @network "homelab_tenant_#{@space}"
  @domain "media.example.test"
  @traefik "traefik:v3.6"
  @idp "hiabtest-idp"
  @issuer "http://#{@idp}:8080"
  @music "/srv/hiabtest-music"

  setup :set_mox_global

  setup do
    start!(@space)
    for role <- Roles.all(), do: SwarmTestDaemon.pull!(Roles.template(role).image)
    StackDaemon.put_env(:ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.DnsProvider, :create_record, fn _zone, _record -> {:ok, %{id: "1"}} end)

    stub(Homelab.Mocks.DnsProvider, :update_record, fn _zone, _id, _record ->
      {:ok, %{id: "1"}}
    end)

    stub(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, _id -> :ok end)
    :ok
  end

  defp install(folders) do
    Pluteus.install(%{
      space: %{name: "Pluteus test", slug: @space},
      domain: @domain,
      oidc_issuer: @issuer,
      oidc_client_id: "pluteus",
      oidc_client_secret: "shh",
      folders: folders
    })
  end

  test "the four apps run, are reached through Traefik only, and come back from a backup" do
    music_folder!()
    start_traefik!()

    assert {:ok, %{space: space, release: release}} =
             install([%{name: "music", host_path: @music, days: 180}])

    start_idp!()
    run!(release)
    apps = Map.new(Deployments.list_deployments(), &{role(&1), &1})
    assert apps.app.tenant_id == space.id

    for {role, app} <- apps do
      assert {role, health(app)} == {role, "healthy"}
      assert {role, published_ports(app)} == {role, []}

      assert {role, Enum.sort(networks(app))} ==
               {role, if(role == :app, do: Enum.sort([@network, ingress()]), else: [@network])}
    end

    assert {_, ping} = exec!(apps.app, ["curl", "-sS", "http://127.0.0.1:4000/rest/ping"])
    assert ping =~ "subsonic-response"

    assert eventually(fn -> through_traefik(apps.app, "/") end, &(&1 =~ ~r/\A30\d /))
    assert eventually(fn -> sign_in(apps.app) end, &(&1 =~ "#{@issuer}/authorize"))
    assert log(apps.app) =~ "No Administrator exists"

    read_only!(apps)
    comes_back_from_a_backup!(apps)
    keeps_its_secrets!(apps)
  end

  test "an install that fails leaves no app, container, volume or space" do
    assert {:ok, %{release: release}} =
             install([%{name: "music", host_path: "/srv/hiabtest-absent", days: 180}])

    assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "t")

    assert Repo.all(Deployment) == []
    assert Homelab.Tenants.get_tenant_by_slug(@space) == {:error, :not_found}
    assert named("/containers/json?all=true&", "homelab_#{@space}_") == []
    assert %{"Volumes" => volumes} = named("/volumes?", "homelab-#{@space}-")
    assert volumes in [nil, []]
  end

  # The sidecar reads what the app stores, and neither can write to the folder.
  defp read_only!(apps) do
    assert {0, _} = exec!(apps.app, ["sh", "-c", "echo hello > /data/storage/hiabtest"])
    assert exec!(apps.sidecar, ["cat", "/data/storage/hiabtest"]) == {0, "hello"}

    for {app, path} <- [
          {apps.sidecar, "/data/storage/refused"},
          {apps.sidecar, "/library/music/refused"},
          {apps.app, "/library/music/refused"}
        ] do
      assert {code, output} = exec!(app, ["touch", path])
      assert code != 0
      assert output =~ "Read-only file system"
    end

    assert {0, _} = exec!(apps.app, ["cat", "/library/music/.pluteus/mount-check"])
  end

  # Pluteus exits while its database is stopped, and nothing but its restart policy starts it.
  defp comes_back_from_a_backup!(apps) do
    # HIAB backs up only to a folder that is mounted into its container, when it has one.
    StackDaemon.in_container(false)
    BackupTarget.configure_local(compression: "gzip", daemon: false)
    before = started_at(apps.db)

    for {role, paths} <- [
          db: ["/var/lib/postgresql/data"],
          app: ["/data/inbox", "/data/storage"]
        ] do
      job = Homelab.Factory.insert(:backup_job, deployment: apps[role])
      assert {:ok, job} = Backups.execute_backup(job)
      assert {job.status, job.error_message} == {:completed, nil}
      assert Enum.sort(Enum.map(job.manifest["mounts"], & &1["path"])) == paths
    end

    assert started_at(apps.db) != before
    assert eventually(fn -> health(apps.app) end, &(&1 == "healthy"))
    assert eventually(fn -> through_traefik(apps.app, "/") end, &(&1 =~ ~r/\A30\d /))
  end

  defp keeps_its_secrets!(apps) do
    secrets = fn ->
      Map.new(apps, fn {role, a} -> {role, Releases.decrypted_secrets(a.id)} end)
    end

    before = secrets.()

    assert {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(apps.app.id))
    run!(release)
    assert secrets.() == before
    assert health(apps.app) == "healthy"

    # A replaced one reaches the container with the next deploy.
    assert {:ok, _} = Releases.put_secret(apps.app.id, "OIDC_CLIENT_SECRET", "rotated")
    assert {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(apps.app.id))
    run!(release)
    assert exec!(apps.app, ["printenv", "OIDC_CLIENT_SECRET"]) == {0, "rotated"}
  end

  # -- around Pluteus --

  defp ingress, do: Infrastructure.internal_network()

  # A folder on the daemon's host with the file Pluteus looks for before it reads one.
  defp music_folder! do
    on_host!("mkdir -p #{@music}/.pluteus && touch #{@music}/.pluteus/mount-check")
    on_host!("chown -R 1000 #{@music}")
    on_exit(fn -> on_host!("rm -rf #{@music}") end)
  end

  defp on_host!(script) do
    url = System.fetch_env!("HOMELAB_TEST_DOCKER_URL")

    {output, status} =
      System.cmd(
        "docker",
        ~w(-H #{String.replace_prefix(url, "http://", "tcp://")} run --rm -v /srv:/srv) ++
          [HelperContainer.image(), "sh", "-c", script],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end

  # Traefik reads the daemon over its TCP port, at the address the daemon has on its bridge.
  defp start_traefik! do
    SwarmTestDaemon.pull!(@traefik)
    assert :ok = Infrastructure.ensure_internal_network()

    assert {:ok, %{"IPAM" => %{"Config" => [%{"Gateway" => host} | _]}}} =
             Client.get("/networks/bridge")

    start_container!("homelab-traefik", %{
      "Image" => @traefik,
      "Cmd" => [
        "--entrypoints.web.address=:80",
        "--entrypoints.websecure.address=:443",
        "--providers.docker=true",
        "--providers.docker.endpoint=tcp://#{host}:2375",
        "--providers.docker.exposedbydefault=false",
        "--providers.docker.network=#{ingress()}"
      ],
      "HostConfig" => %{"NetworkMode" => ingress()}
    })
  end

  # What an OIDC client reads before it sends anyone to sign in, served from the space's
  # network. The sidecar's image has Python.
  defp start_idp! do
    document =
      Jason.encode!(%{
        issuer: @issuer,
        authorization_endpoint: "#{@issuer}/authorize",
        token_endpoint: "#{@issuer}/token",
        jwks_uri: "#{@issuer}/jwks",
        scopes_supported: ["openid", "profile", "email"],
        response_types_supported: ["code"],
        subject_types_supported: ["public"],
        id_token_signing_alg_values_supported: ["RS256"],
        code_challenge_methods_supported: ["S256"]
      })

    script = """
    import http.server, os

    class Provider(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            known = self.path == "/.well-known/openid-configuration"
            body = os.environ["DOCUMENT"] if known else '{"keys": []}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body.encode())

    http.server.HTTPServer(("", 8080), Provider).serve_forever()
    """

    start_container!(@idp, %{
      "Image" => Roles.template(:sidecar).image,
      "Entrypoint" => ["python", "-c", script],
      "Env" => ["DOCUMENT=#{document}"],
      "HostConfig" => %{"NetworkMode" => @network}
    })
  end

  # -- asking the apps --

  defp role(deployment), do: String.to_existing_atom(deployment.app_template.source_id)

  defp inspect!(deployment) do
    %{external_id: id} = Deployments.get_deployment!(deployment.id)
    assert {:ok, container} = Client.get("/containers/#{id}/json")
    container
  end

  defp health(deployment), do: inspect!(deployment)["State"]["Health"]["Status"]
  defp networks(app), do: Map.keys(inspect!(app)["NetworkSettings"]["Networks"])

  defp published_ports(deployment) do
    for {port, [_ | _] = bindings} <- inspect!(deployment)["NetworkSettings"]["Ports"] || %{},
        do: {port, bindings}
  end

  defp exec!(deployment, command) do
    %{external_id: container} = Deployments.get_deployment!(deployment.id)

    assert {:ok, %{"Id" => exec}} =
             Client.post("/containers/#{container}/exec", %{
               "Cmd" => command,
               "Tty" => true,
               "AttachStdout" => true,
               "AttachStderr" => true
             })

    assert {:ok, output} = Client.post("/exec/#{exec}/start", %{"Tty" => true, "Detach" => false})
    assert {:ok, %{"ExitCode" => code}} = Client.get("/exec/#{exec}/json")
    output = if is_binary(output), do: output, else: Jason.encode!(output)
    {code, String.trim(output)}
  end

  # The status and the redirect of `https://<domain><path>`, asked of Traefik.
  defp through_traefik(app, path) do
    {_, answer} =
      exec!(app, [
        "curl",
        "-sk",
        "-H",
        "Accept: text/html",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code} %{redirect_url}",
        "--connect-to",
        "#{@domain}:443:homelab-traefik:443",
        "https://#{@domain}#{path}"
      ])

    answer
  end

  # Every address on the way from the front page to the identity provider.
  defp sign_in(app, path \\ "/", seen \\ "", hops \\ 5) do
    [_status | location] = String.split(through_traefik(app, path), " ", parts: 2)
    location = List.first(location) || ""
    seen = seen <> location <> "\n"

    case URI.parse(location) do
      %URI{host: @domain, path: next} when hops > 0 -> sign_in(app, next, seen, hops - 1)
      _ -> seen
    end
  end

  defp log(deployment) do
    %{external_id: id} = Deployments.get_deployment!(deployment.id)
    assert {:ok, log} = Client.get("/containers/#{id}/logs?stdout=true&stderr=true")
    log
  end

  defp named(path, name) do
    filters = URI.encode(Jason.encode!(%{"name" => [name]}))
    assert {:ok, found} = Client.get("#{path}filters=#{filters}")
    found
  end
end
