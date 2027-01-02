defmodule Homelab.LiveApp do
  @moduledoc """
  What an app HIAB installs needs around it on a real daemon, and questions to ask its
  container, for the `:integration` tests of the curated stacks (`Homelab.LiveStack`).
  """

  import ExUnit.Assertions
  import Homelab.LiveStack, only: [start_container!: 2]
  import Mox, only: [stub: 3]

  alias Homelab.{Deployments, Infrastructure, StackDaemon, SwarmTestDaemon}
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Mocks.DnsProvider

  @traefik "traefik:v3.6"
  @python "python:3-alpine"
  @idp "hiabtest-idp"
  @issuer "http://#{@idp}:8080"

  @doc "The network Traefik reaches the apps on."
  def ingress, do: Infrastructure.internal_network()

  @doc "The issuer that `start_idp!/1` stands in for."
  def issuer, do: @issuer

  @doc "Keeps a release from starting HIAB's own Traefik, and from a DNS provider."
  def without_ingress_or_dns! do
    StackDaemon.put_env(:ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    stub(DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(DnsProvider, :create_record, fn _zone, _record -> {:ok, %{id: "1"}} end)
    stub(DnsProvider, :update_record, fn _zone, _id, _record -> {:ok, %{id: "1"}} end)
    stub(DnsProvider, :delete_record, fn _zone, _id -> :ok end)
    :ok
  end

  @doc """
  Starts a Traefik with HIAB's provider settings, which answers to `aliases` too. It reads
  the daemon over its TCP port, at the address the daemon has on its bridge, and its
  services too on a Swarm manager. Its API is on 8080 and it reads the files HIAB writes in
  `/dynamic`, as HIAB's own does. `flags` are added to its command.

  `more` can have its `:env`, and `:files` to put in it, as `{path, contents}`.
  """
  def start_traefik!(aliases \\ [], flags \\ [], more \\ []) do
    SwarmTestDaemon.pull!(@traefik)
    assert :ok = Infrastructure.ensure_internal_network()

    assert {:ok, %{"IPAM" => %{"Config" => [%{"Gateway" => host} | _]}}} =
             Client.get("/networks/bridge")

    id =
      SwarmTestDaemon.create_container!("homelab-traefik", %{
        "Image" => @traefik,
        "Cmd" =>
          [
            "--api.insecure=true",
            "--entrypoints.web.address=:80",
            "--entrypoints.websecure.address=:443",
            "--providers.file.directory=/dynamic",
            "--providers.file.watch=true"
          ] ++ flags ++ Enum.flat_map(providers(), &provider_flags(&1, host)),
        "Env" => Keyword.get(more, :env, []),
        "HostConfig" => %{
          "NetworkMode" => ingress(),
          "Mounts" => [%{"Type" => "volume", "Target" => "/dynamic"}]
        },
        "NetworkingConfig" => %{"EndpointsConfig" => %{ingress() => %{"Aliases" => aliases}}}
      })

    if files = more[:files], do: assert(:ok = HelperContainer.put_files(id, files))
    assert {:ok, _} = Client.post("/containers/#{id}/start")
    id
  end

  defp providers do
    assert {:ok, %{"Swarm" => %{"LocalNodeState" => state}}} = Client.get("/info")
    if state == "active", do: ["docker", "swarm"], else: ["docker"]
  end

  defp provider_flags(provider, host) do
    [
      "--providers.#{provider}=true",
      "--providers.#{provider}.endpoint=tcp://#{host}:2375",
      "--providers.#{provider}.exposedbydefault=false",
      "--providers.#{provider}.network=#{ingress()}"
    ]
  end

  @doc """
  Serves what an OIDC client reads before it sends anyone to sign in, on `network`. Returns
  the container's id.
  """
  def start_idp!(network) do
    SwarmTestDaemon.pull!(@python)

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
      "Image" => @python,
      "Entrypoint" => ["python", "-c", script],
      "Env" => ["DOCUMENT=#{document}"],
      "HostConfig" => %{"NetworkMode" => network}
    })
  end

  @doc "What Docker says about the deployment's container."
  def inspect!(deployment) do
    assert {:ok, container} = Client.get("/containers/#{container!(deployment)}/json")
    container
  end

  def health(deployment), do: inspect!(deployment)["State"]["Health"]["Status"]
  def networks(deployment), do: Map.keys(inspect!(deployment)["NetworkSettings"]["Networks"])

  def published_ports(deployment) do
    for {port, [_ | _] = bindings} <- inspect!(deployment)["NetworkSettings"]["Ports"] || %{},
        do: {port, bindings}
  end

  @doc "Runs `command` in the container of a deployment, or in the one with an id."
  def exec!(%{} = deployment, command), do: exec!(container!(deployment), command)

  def exec!(container, command) do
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

  def log(deployment) do
    assert {:ok, log} =
             Client.get("/containers/#{container!(deployment)}/logs?stdout=true&stderr=true")

    log
  end

  @doc "What the daemon lists at `path`, which ends in `?` or `&`, with `name` in its name."
  def named(path, name) do
    filters = URI.encode(Jason.encode!(%{"name" => [name]}))
    assert {:ok, found} = Client.get("#{path}filters=#{filters}")
    found
  end

  defp container!(deployment), do: Deployments.get_deployment!(deployment.id).external_id
end
