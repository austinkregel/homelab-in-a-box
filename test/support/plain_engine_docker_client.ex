defmodule Homelab.Docker.PlainEngineClient do
  @moduledoc """
  Test default for the Docker client (config/test.exs): a daemon that is not part of a
  Swarm, holds every app's route network, lists no container and runs no Traefik, and that
  answers nothing else.

  `GET /services` answers 503, which is what Docker answers on a daemon that is not part
  of a swarm, so the question "is this deployment still running as a Swarm service?"
  (`Homelab.Deployments.Reclaim.stranded_among/1`, asked before a release is planned for
  a deployment that names a workload) has the answer most installs give: no swarm, so
  nothing is stranded.

  `Homelab.Deployments.RouteNetwork.prepare/2`, which runs before every routed container
  starts, finds the network there and no Traefik to connect to it, so a release that is
  about something else gets past it.

  Every other request gets `Homelab.Docker.UnavailableClient`'s
  answer, unchanged, so the many code paths that incidentally reach the Docker client
  behave as they do against a daemon that cannot be reached.

  Tests that need a different daemon opt in per process with
  `Process.put(:docker_client, Homelab.Mocks.DockerClient)`, or globally in an
  `async: false` test, as before. A test that means a daemon that cannot be reached at
  all sets `Homelab.Docker.UnavailableClient`.
  """

  @behaviour Homelab.Behaviours.DockerClient

  alias Homelab.Docker.UnavailableClient

  @not_a_swarm {:error,
                {:http_error, 503,
                 %{
                   "message" =>
                     "This node is not a swarm manager. Use \"docker swarm init\" or " <>
                       "\"docker swarm join\" to connect this node to swarm and try again."
                 }}}

  @impl true
  def get(path, opts \\ [])
  def get("/services", _opts), do: @not_a_swarm
  def get("/info", _opts), do: {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

  # None that has addresses, for `RouteMove`, which asks whether there is room for more.
  def get("/networks", _opts), do: {:ok, []}

  def get("/networks/homelab_route_" <> _id = path, _opts),
    do: {:ok, %{"Name" => String.replace_prefix(path, "/networks/", "")}}

  # What is on `homelab-iab-internal`, which `RouteMove` asks on every pass.
  def get(
        "/containers/json?all=true&filters=%7B%22network%22%3A%5B%22homelab-iab-internal" <> _,
        _
      ),
      do: {:ok, []}

  # Every container there is, which `CrossSpaceNames` asks about.
  def get("/containers/json?all=true", _opts), do: {:ok, []}

  def get("/containers/homelab-traefik/json", _opts), do: {:error, {:not_found, %{}}}
  def get(path, opts), do: UnavailableClient.get(path, opts)

  @impl true
  def post(path, body \\ nil, opts \\ []), do: UnavailableClient.post(path, body, opts)

  @impl true
  def delete(path, opts \\ []), do: UnavailableClient.delete(path, opts)

  @impl true
  def post_stream(path, opts \\ []), do: UnavailableClient.post_stream(path, opts)

  @impl true
  def stream_events(filters \\ %{}, opts \\ []),
    do: UnavailableClient.stream_events(filters, opts)

  @impl true
  def build(query, context, on_event), do: UnavailableClient.build(query, context, on_event)

  @impl true
  def push(image, opts \\ []), do: UnavailableClient.push(image, opts)

  @impl true
  def upload_archive(container, path, tar),
    do: UnavailableClient.upload_archive(container, path, tar)

  @impl true
  def get_stream(path, acc, fun, opts \\ []),
    do: UnavailableClient.get_stream(path, acc, fun, opts)

  @impl true
  def put_stream(path, chunks, opts \\ []), do: UnavailableClient.put_stream(path, chunks, opts)
end
