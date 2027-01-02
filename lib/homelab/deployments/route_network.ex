defmodule Homelab.Deployments.RouteNetwork do
  @moduledoc """
  The Docker network a routed app shares with Traefik and with nothing else.

  Every deployment that carries a route has one, `homelab_route_<deployment id>`: an app
  with a domain, a datastore with a TCP route, or the netns donor whose container carries
  its children's routes. Two members only, Traefik and that container, so an app reaches
  no other space's app, and neither HIAB nor its databases, through the network its own
  route runs over.

  The name keys on the deployment's id, which is unique and never changes, so two spaces
  whose names sanitize alike do not share a network and a renamed app keeps its own.

  A netns donor's children have no endpoint of their own, and Traefik reads ONE network per
  container from its label, so all their routes run over the donor's network. They share
  the donor's namespace already.

  ## Which network a running workload is on

  `name/1` is where a deployment belongs. A workload created before route networks existed
  is still on the shared system network (or, for a TCP route, reached on its space's
  network), and its Traefik label says so: `of_labels/1` reads it. Granting and severing a
  route act on the network the running workload's label names, because that is the one
  Traefik resolves it on.
  """

  require Logger

  alias Homelab.Deployments.Deployment
  alias Homelab.Docker.{KnownRoutes, Network}
  alias Homelab.Infrastructure

  @prefix "homelab_route_"
  @label_keys ["traefik.docker.network", "traefik.swarm.network"]

  @doc "The deployment's own route network."
  @spec name(Deployment.t()) :: String.t()
  def name(%Deployment{id: id}), do: @prefix <> to_string(id)

  @doc "What every route network's name starts with."
  @spec prefix() :: String.t()
  def prefix, do: @prefix

  @doc "Whether `network` is some deployment's route network."
  @spec route_network?(String.t()) :: boolean()
  def route_network?(network), do: String.starts_with?(network, @prefix)

  @doc "The network the labels of a running workload tell Traefik to reach it on, or nil."
  @spec of_labels(map() | nil) :: String.t() | nil
  def of_labels(labels), do: Enum.find_value(@label_keys, &Map.get(labels || %{}, &1))

  @doc """
  Whether a workload's labels carry TCP routes and no HTTP one. Such a workload is reached
  by clients that hold connections open, and its route is not cut while it is unready.
  """
  @spec tcp_only?(map() | nil) :: boolean()
  def tcp_only?(labels) do
    keys = Map.keys(labels || %{})

    Enum.any?(keys, &String.starts_with?(&1, "traefik.tcp.routers.")) and
      not Enum.any?(keys, &String.starts_with?(&1, "traefik.http.routers."))
  end

  @doc """
  Creates the deployment's route network and puts Traefik on it.

  `{:error, reason}` when either could not be done: a workload started then would have no
  route, so the caller stops there. With no Traefik container there is nothing to connect,
  and `Infrastructure.sync_traefik_networks/0` connects it once there is.

  `reading` as for `Network.ensure_for_workload/2`.
  """
  @spec prepare(String.t(), KnownRoutes.reading()) :: :ok | {:error, term()}
  def prepare(network, reading \\ :wait) do
    with :ok <- Network.ensure_for_workload(network, reading),
         do: Infrastructure.connect_traefik_to_network(network)
  end

  @doc """
  Takes Traefik off a route network no deployment routes over, and removes the network.

  One that still holds a container, running or stopped, is left and reported:
  `{:error, {:network_in_use, network, names}}`. A stopped container cannot start again
  once a network it is on is gone.
  """
  @spec remove(String.t()) :: :ok | {:error, term()}
  def remove(network) do
    with :ok <- Infrastructure.disconnect_traefik_from_network(network),
         do: Network.remove_unused(network)
  end

  @doc """
  `remove/1`, but only when no container besides Traefik's is on the network, which is
  otherwise left as it is with Traefik on it.
  """
  @spec remove_if_unused(String.t()) :: :ok | {:error, term()}
  def remove_if_unused(network) do
    case Network.containers(network) do
      {:ok, names} ->
        if names -- [Infrastructure.traefik_container()] == [], do: remove(network), else: :ok

      {:error, reason} ->
        {:error, reason}
    end
  end
end
