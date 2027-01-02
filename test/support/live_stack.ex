defmodule Homelab.LiveStack do
  @moduledoc """
  An observability stack on a real daemon, for the `:integration` tests of it
  (`Homelab.SwarmTestDaemon`).

  An `alpine` container stands in for HIAB's own: it joins the stack's network the way HIAB
  does, and the stack is asked from inside it, since none of its apps publishes a port.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Homelab.{Deployments, StackDaemon}
  alias Homelab.Deployments.{ReleaseRunner, Releases, RouteNetwork}
  alias Homelab.Docker.{Client, HelperContainer, ReqClient}
  alias Homelab.Observability.{StackHttp, StackRoles}
  alias Homelab.SwarmTestDaemon

  @self "hiabtest-self"

  @doc "The name of the container that stands in for HIAB's."
  def self_name, do: @self

  @doc """
  Sets the daemon up for a stack in the space with the slug `space`, and returns the id of
  the container that stands in for HIAB's. Everything named after the space is removed when
  the test ends. `plain: true` takes the daemon outside a swarm.
  """
  def start!(space, opts \\ []) do
    if opts[:plain],
      do: SwarmTestDaemon.use_plain!(global: true),
      else: SwarmTestDaemon.use!(global: true)

    SwarmTestDaemon.pull!(HelperContainer.image())
    StackDaemon.put_env(:orchestrator, Homelab.Orchestrators.DockerEngine)
    hostname = System.get_env("HOSTNAME")
    url = ReqClient.base_url()

    on_exit(fn ->
      if hostname, do: System.put_env("HOSTNAME", hostname), else: System.delete_env("HOSTNAME")
      clean_up(space, url)
    end)

    self =
      start_container!(@self, %{
        "Image" => HelperContainer.image(),
        "Cmd" => ["sleep", "100000"]
      })

    System.put_env("HOSTNAME", String.slice(self, 0, 12))
    asked_from(self)
    self
  end

  @doc "Creates and starts a container, which is removed when the test ends."
  def start_container!(name, body) do
    id = SwarmTestDaemon.create_container!(name, body)
    assert {:ok, _} = Client.post("/containers/#{id}/start")
    id
  end

  # Straight to the daemon's URL: the client's own configuration is put back by the time
  # this runs.
  defp clean_up(space, url) do
    %{body: containers} =
      Req.get!("#{url}/containers/json",
        params: [all: true, filters: Jason.encode!(%{"name" => ["homelab_#{space}_"]})]
      )

    for %{"Id" => id} <- containers, do: delete!("#{url}/containers/#{id}?force=true&v=true")

    for name <- ["homelab-traefik", @self],
        do: delete!("#{url}/containers/#{name}?force=true&v=true")

    route_networks =
      for %{"NetworkSettings" => %{"Networks" => networks}} <- containers,
          network <- Map.keys(networks),
          RouteNetwork.route_network?(network),
          do: network

    for network <- ["homelab_tenant_#{space}" | Enum.uniq(route_networks)],
        do: remove_network!("#{url}/networks/#{network}")

    %{body: %{"Volumes" => volumes}} =
      Req.get!("#{url}/volumes",
        params: [filters: Jason.encode!(%{"name" => ["homelab-#{space}-"]})]
      )

    for %{"Name" => name} <- volumes || [], do: delete!("#{url}/volumes/#{name}")
  end

  defp delete!(url) do
    assert {:ok, %Req.Response{status: status}} = Req.delete(url, retry: false)
    assert status in [200, 204, 404]
  end

  @doc """
  Removes the network at `url`, and waits until it is gone. A Swarm manager lets go of it a
  moment after the last container or task on it has gone, and still lists it for a moment
  after it has answered that it is removed. A container that is put on it then cannot start.
  """
  def remove_network!(url, tries \\ 30) do
    assert {:ok, answer} = Req.delete(url, retry: false)
    assert {:ok, %{status: status}} = Req.get(url, retry: false)

    cond do
      status == 404 -> :ok
      tries > 0 -> Process.sleep(1_000) && remove_network!(url, tries - 1)
      true -> flunk("#{url} was not removed: #{inspect(answer)}")
    end
  end

  @doc "Runs `release`, and asserts that every step of it did what it had to."
  def run!(release) do
    assert :ok = ReleaseRunner.run(release.id, owner: "t")
    release = Releases.get_release(release.id)

    unfinished =
      for step <- release.steps,
          step.status not in [:completed, :skipped] or step.reason_type == "note",
          do: {step.type, step.status, step.reason_message}

    assert {release.status, unfinished} == {:running, []}
    release
  end

  @doc "Deploys `deployment` on its own."
  def deploy!(deployment) do
    assert {:ok, release} =
             Deployments.deploy_release(Deployments.get_deployment!(deployment.id))

    run!(release)
  end

  @doc "When the container of `deployment`, which is running, started."
  def started_at(deployment) do
    %{external_id: id} = Deployments.get_deployment!(deployment.id)

    assert {:ok, %{"State" => %{"StartedAt" => at, "Running" => true}}} =
             Client.get("/containers/#{id}/json")

    at
  end

  @doc "The helper containers that were not removed."
  def helpers_left do
    filters = URI.encode(Jason.encode!(%{"label" => ["homelab.helper"]}))
    assert {:ok, containers} = Client.get("/containers/json?all=true&filters=#{filters}")
    containers
  end

  # -- asking the stack, from the container that stands in for HIAB's --

  # HIAB's own requests to the stack are made from there too.
  defp asked_from(self) do
    StackDaemon.put_env(StackHttp,
      plug: fn conn ->
        {:ok, sent, conn} = Plug.Conn.read_body(conn)
        post = if conn.method == "POST", do: ["--post-data", sent], else: []
        [type | _] = Plug.Conn.get_req_header(conn, "content-type") ++ ["*/*"]
        url = "http://#{conn.host}:#{conn.port}#{conn.request_path}?#{conn.query_string}"
        body = fetch(self, url, "Content-Type: #{type}", post)
        Plug.Conn.resp(conn, if(body =~ ~r/^wget: /m, do: 502, else: 200), body)
      end
    )
  end

  @doc "The answer of the app with the slug `slug`, at the port of `role`."
  def get(self, space, slug, role, path, header \\ "Accept: */*"),
    do: fetch(self, "http://homelab_#{space}_#{slug}:#{StackRoles.port(role)}#{path}", header)

  @doc "What `wget` printed for `url`: the answer, or a line that starts with `wget: `."
  def fetch(self, url, header \\ "Accept: */*", more \\ []) do
    assert {:ok, %{"Id" => exec}} =
             Client.post("/containers/#{self}/exec", %{
               "Cmd" => ["wget", "-qO-", "--header", header] ++ more ++ [url],
               "Tty" => true,
               "AttachStdout" => true,
               "AttachStderr" => true
             })

    assert {:ok, output} = Client.post("/exec/#{exec}/start", %{"Tty" => true, "Detach" => false})
    if is_binary(output), do: output, else: Jason.encode!(output)
  end

  @doc """
  Asks until `done?` takes the answer, once a second. What was collected is searchable some
  seconds after it arrives: a scrape is every 15 s and a rule is evaluated every 30 s to a
  minute.
  """
  def eventually(ask, done?, tries \\ 180) do
    answer = ask.()

    cond do
      matches?(done?, answer) -> true
      tries == 0 -> flunk("never got the expected answer; the last was: #{inspect(answer)}")
      true -> Process.sleep(1_000) && eventually(ask, done?, tries - 1)
    end
  end

  defp matches?(done?, answer) do
    done?.(answer)
  rescue
    MatchError -> false
  end
end
