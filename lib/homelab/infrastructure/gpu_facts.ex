defmodule Homelab.Infrastructure.GpuFacts do
  @moduledoc """
  What a swarm can ACTUALLY do with a GPU, read from `GET /nodes`, as opposed to
  what a deployment's config claims it wants.

  This module exists because of one specific failure: under Swarm, a GPU request
  the cluster cannot satisfy **does not error**. Reserve a generic resource no
  node advertises and the task sits `pending` forever, with an empty error field
  and a service that looks deployed. That is a fact about the nodes' `daemon.json`,
  which is not writable through any API, so we read what the nodes advertise and
  refuse the deploy rather than let the operator watch a task hang.

  Docker Engine needs no such check: a GPU request the daemon cannot meet fails at
  container start with the daemon's own reason (`could not select device driver
  "nvidia" with capabilities: [[gpu]]` without the NVIDIA runtime), and the deploy
  fails with it.
  """

  alias Homelab.Docker.Client

  @doc """
  The generic-resource kinds the swarm's nodes actually advertise, e.g.
  `["NVIDIA-GPU"]`. `{:ok, []}` means the nodes were read and none offers a GPU,
  which is exactly what makes a request unschedulable.

  `{:error, reason}` means the nodes could not be read: the daemon's reason, or
  `{:unexpected_nodes_body, body}` when `/nodes` answered with something that is not
  a list of nodes.
  """
  def advertised_kinds do
    case Client.get("/nodes") do
      {:ok, nodes} when is_list(nodes) ->
        if Enum.all?(nodes, &is_map/1),
          do: {:ok, kinds_of(nodes)},
          else: {:error, {:unexpected_nodes_body, nodes}}

      {:ok, other} ->
        {:error, {:unexpected_nodes_body, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp kinds_of(nodes) do
    nodes
    |> Enum.flat_map(&node_generic_resources/1)
    |> Enum.map(&resource_kind/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  Checks a GPU request against the SWARM cluster before we deploy it.

  Returns `:ok`, `{:error, message}` naming the exact `daemon.json` change that would
  make it schedulable, or `{:error, {:gpu_check_failed, reason}}` when the nodes could
  not be read. An unchecked request is refused like an unschedulable one: Swarm accepts
  either and leaves the task `pending` with the app down (an update stops the old task
  first). The refusal comes before the pull and before any service is touched, so what
  is running keeps running.
  """
  def preflight_swarm(nil), do: :ok

  def preflight_swarm(%{kind: kind, vendor: vendor}) do
    case advertised_kinds() do
      {:ok, []} ->
        {:error, no_gpu_nodes_message(kind, vendor)}

      {:ok, kinds} ->
        if kind in kinds,
          do: :ok,
          else: {:error, kind_mismatch_message(kind, kinds)}

      {:error, reason} ->
        {:error, {:gpu_check_failed, reason}}
    end
  end

  # --- messages -------------------------------------------------------------
  #
  # These are the actual remediation, not a restatement of the error. The operator
  # cannot fix any of this from our UI -- it all lives in daemon.json on the host --
  # so the message has to carry the fix.

  defp no_gpu_nodes_message(kind, vendor) do
    """
    No node in this swarm advertises a GPU, so this service would sit pending forever \
    rather than fail. Swarm cannot pass devices (--device is rejected in swarm mode); \
    a GPU is only reachable as a generic resource the node declares.

    On the GPU node, add to /etc/docker/daemon.json:

        {
          "default-runtime": "#{vendor}",
          "node-generic-resources": ["#{kind}=<gpu-uuid>"]
        }

    then restart the daemon. `default-runtime` is what actually puts the device in \
    the container; the generic resource only decides which node the task lands on. \
    Both are required.\
    """
  end

  defp kind_mismatch_message(kind, advertised) do
    """
    This service asks for the resource "#{kind}", but the nodes in this swarm \
    advertise: #{Enum.map_join(advertised, ", ", &~s("#{&1}"))}. Swarm matches the \
    kind byte-for-byte and does not warn on a miss -- the task would sit pending \
    forever.

    Either set the GPU resource kind to one of the above, or change \
    "node-generic-resources" in the node's /etc/docker/daemon.json to advertise \
    "#{kind}".\
    """
  end

  defp node_generic_resources(node) do
    node
    |> Map.get("Description", %{})
    |> Kernel.||(%{})
    |> Map.get("Resources", %{})
    |> Kernel.||(%{})
    |> Map.get("GenericResources", [])
    |> List.wrap()
  end

  # A node advertises either a NAMED resource (a specific GPU, by uuid) or a DISCRETE
  # one (a count). Both carry the Kind, which is the only part we match on.
  defp resource_kind(%{"NamedResourceSpec" => %{"Kind" => kind}}), do: kind
  defp resource_kind(%{"DiscreteResourceSpec" => %{"Kind" => kind}}), do: kind
  defp resource_kind(_resource), do: nil
end
