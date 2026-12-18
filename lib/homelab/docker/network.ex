defmodule Homelab.Docker.Network do
  @moduledoc """
  Creates the Docker networks workloads attach to, with a driver the daemon can
  actually use.

  The driver is not a free choice. A Swarm service can only attach to a
  swarm-scoped (overlay) network — a task may be scheduled on any node, so a
  node-local bridge is meaningless to it, and `/services/create` rejects one
  outright ("cannot be used with services"). Overlays here are always
  `Attachable`, which is what lets a *standalone* container join one too — both
  because `Homelab.Infrastructure` runs Traefik as a plain container that
  `/networks/connect`s to every published network, and because an adopted stack's
  containers are plain containers.

  That is why the driver keys off the DAEMON's swarm state rather than the
  selected orchestrator: an attachable overlay serves containers *and* services,
  so on a swarm-enabled daemon it is the right driver either way, while on a
  daemon without swarm it is not even creatable. Keying off the orchestrator
  setting would also be unusable in `Homelab.Bootstrap`, which creates the
  backbone network before the database that stores the setting exists.
  """

  require Logger

  alias Homelab.Docker.Client

  @bridge %{"Driver" => "bridge"}
  @overlay %{"Driver" => "overlay", "Attachable" => true}

  # Docker's built-in networks. They always exist, they are never ours to create, and
  # they are not removable — `ensure_for_workload/1` would otherwise read `host`'s
  # driver as "not the driver I wanted", find nothing attached (the daemon reports no
  # container list for it) and try to recreate the host network out from under the
  # daemon.
  @predefined ~w(host none bridge)

  @doc """
  The `/networks/create` attributes this daemon needs: an attachable overlay when this
  node can drive Swarm, otherwise a bridge.

  Keyed off `swarm_manager?/0`, not `swarm_active?/0`. Creating an overlay is a
  control-plane call, so a WORKER — which is "active" in the swarm but has no control
  plane — cannot make one. It must agree with the orchestrator choice, which is keyed
  off the same question: a node that runs plain containers needs plain bridges.

  A daemon that cannot be asked is an error, not a bridge: on a manager a bridge is the
  wrong driver, and `ensure_for_workload/1` would tear down an overlay to make one.
  """
  @spec attrs() :: {:ok, map()} | {:error, term()}
  def attrs do
    with {:ok, manager?} <- swarm_manager() do
      {:ok, if(manager?, do: @overlay, else: @bridge)}
    end
  end

  @doc """
  Ensures a system network exists (the backbone, Bootstrap's). An existing network
  is accepted whatever its driver — these carry standalone containers, which are
  happy on a bridge or on an attachable overlay.
  """
  @spec ensure(String.t()) :: :ok | {:error, term()}
  def ensure(name) when name in @predefined, do: :ok
  def ensure("container:" <> _id), do: :ok

  def ensure(name) do
    case inspect_network(name) do
      {:ok, _network} -> :ok
      :not_found -> create(name)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Ensures a network a workload attaches to exists *and* has a driver that workload
  can use.

  A network created before swarm was enabled is a local bridge, which Swarm
  refuses to attach a service to — and Docker cannot change a network's driver in
  place, so it has to be recreated. That is only safe while nothing is attached, so
  a network with live containers on it is reported rather than torn out from under
  them.

  Docker's predefined networks (`host`, `none`, `bridge`) short-circuit: a host-network
  workload names `host` here, and that network is neither creatable nor removable.

  So does `container:<id>`, which is not a network name at all — it is a workload
  saying "put me in that container's namespace". Treating it as one would have the
  daemon 404 on `/networks/container:abc`, read that as "does not exist", and try to
  CREATE a network by that name.
  """
  @spec ensure_for_workload(String.t()) :: :ok | {:error, term()}
  def ensure_for_workload(name) when name in @predefined, do: :ok
  def ensure_for_workload("container:" <> _id), do: :ok

  def ensure_for_workload(name) do
    case inspect_network(name) do
      :not_found ->
        create(name)

      # Recreating destroys a network, so only ever do it on a driver we positively
      # read back as wrong. A response without a `Driver` tells us nothing, and
      # "nothing" is not grounds for a teardown.
      {:ok, %{"Driver" => driver}} when driver in [nil, ""] ->
        :ok

      {:ok, %{"Driver" => actual} = network} ->
        with {:ok, %{"Driver" => wanted}} <- attrs(),
             do: keep_or_recreate(name, network, actual, wanted)

      {:ok, _network} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `LocalNodeState` is "active" on a node that has joined a swarm, and "inactive"
  # otherwise. A daemon that cannot be reached is treated as non-swarm: the caller
  # is about to fail on its own Docker call anyway, and guessing "overlay" would
  # turn that into a confusing network error instead.
  @spec swarm_active?() :: boolean()
  def swarm_active? do
    case Client.get("/info") do
      {:ok, %{"Swarm" => %{"LocalNodeState" => "active"}}} -> true
      _ -> false
    end
  end

  @doc """
  Whether this daemon can DRIVE Swarm — i.e. it is a manager.

  `swarm_active?/0` is not the same question. `LocalNodeState` is `"active"` on a
  WORKER too: the node is in the swarm, but the control plane lives on the managers,
  so `/services/create`, `/swarm` and overlay-network creation all come back with
  "This node is not a swarm manager."

  Every capability decision (which orchestrator to run, whether a network can be an
  overlay) has to key off manager-ness, not membership — otherwise homelab running on
  a worker would confidently choose the Swarm orchestrator and then fail every single
  deploy. `ControlAvailable` is the daemon's own word for "I am a manager".

  Only two node states answer the question: `"active"` (a manager or a worker, as
  `ControlAvailable` says) and `"inactive"` (not in a swarm). A daemon that cannot be
  reached is `{:error, reason}`, and so is a node that is `"locked"`, `"pending"` or in
  `"error"` (`{:error, {:swarm_state, state}}`): none of them has said whether it is a
  manager, and reading that as "no" is how a Swarm host gets treated as Docker Engine.
  """
  @spec swarm_manager() :: {:ok, boolean()} | {:error, term()}
  def swarm_manager do
    case Client.get("/info") do
      {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => manager?}}}
      when is_boolean(manager?) ->
        {:ok, manager?}

      {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}} ->
        {:ok, false}

      {:ok, %{"Swarm" => %{"LocalNodeState" => state}}} ->
        {:error, {:swarm_state, state}}

      {:ok, _info} ->
        {:error, :swarm_state_missing}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create(name) do
    with {:ok, attrs} <- attrs() do
      case Client.post("/networks/create", Map.put(attrs, "Name", name)) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, {:network_create_failed, reason}}
      end
    end
  end

  defp keep_or_recreate(_name, _network, driver, driver), do: :ok

  defp keep_or_recreate(name, network, actual, wanted),
    do: recreate(name, network, actual, wanted)

  defp recreate(name, network, actual, wanted) do
    case attached_containers(network) do
      [] ->
        Logger.warning(
          "Network #{name} has driver #{actual} but this daemon needs #{wanted}; " <>
            "nothing is attached to it, so recreating it."
        )

        with :ok <- remove(name), do: create(name)

      attached ->
        Logger.error(
          "Network #{name} has driver #{actual} but this daemon needs #{wanted}, and " <>
            "a driver cannot be changed in place. Containers are attached to it " <>
            "(#{Enum.join(attached, ", ")}), so it is not safe to recreate automatically."
        )

        {:error, {:network_driver_mismatch, name, actual, wanted, attached}}
    end
  end

  defp remove(name) do
    case Client.delete("/networks/#{name}") do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> :ok
      {:error, reason} -> {:error, {:network_remove_failed, name, reason}}
    end
  end

  defp attached_containers(network) do
    network
    |> Map.get("Containers")
    |> Kernel.||(%{})
    |> Map.values()
    |> Enum.map(&(&1["Name"] || ""))
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  The CIDRs a network hands out, from its IPAM config. `[]` when it does not exist.

  Needed by a firewalled network donor (gluetun): its kill-switch drops any reply that
  is not headed for the tunnel, so the subnets Traefik reaches it from have to be named
  explicitly in `FIREWALL_OUTBOUND_SUBNETS`. Read from the daemon rather than assumed,
  because Docker picks these from its address pool and they differ per host.

  Best-effort by design: a donor whose subnets could not be read should still deploy,
  and the readiness check is what tells the operator the route will not work.
  """
  @spec subnets(String.t()) :: [String.t()]
  def subnets(name) when name in @predefined, do: []
  def subnets("container:" <> _id), do: []

  def subnets(name) do
    case inspect_network(name) do
      {:ok, network} ->
        network
        |> get_in(["IPAM", "Config"])
        |> List.wrap()
        |> Enum.map(&(is_map(&1) && &1["Subnet"]))
        |> Enum.filter(&is_binary/1)

      _ ->
        []
    end
  end

  defp inspect_network(name) do
    case Client.get("/networks/#{name}") do
      {:ok, network} -> {:ok, network}
      {:error, {:not_found, _}} -> :not_found
      {:error, reason} -> {:error, reason}
    end
  end
end
