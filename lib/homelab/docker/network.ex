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

  alias Homelab.Deployments.NetworkRange
  alias Homelab.Docker.{Client, KnownRoutes}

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

  Keyed off `swarm_manager/0`, not swarm membership. Creating an overlay is a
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
      :not_found -> create(name, :wait)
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

  A bridge gets its addresses from HIAB, which needs the host's routes for that. With
  `:known` the caller does not wait for them to be read (`Homelab.Docker.KnownRoutes`).
  """
  @spec ensure_for_workload(String.t(), KnownRoutes.reading()) :: :ok | {:error, term()}
  def ensure_for_workload(name, reading \\ :wait)
  def ensure_for_workload(name, _reading) when name in @predefined, do: :ok
  def ensure_for_workload("container:" <> _id, _reading), do: :ok

  def ensure_for_workload(name, reading) do
    case inspect_network(name) do
      :not_found ->
        create(name, reading)

      # Recreating destroys a network, so only ever do it on a driver we positively
      # read back as wrong. A response without a `Driver` tells us nothing, and
      # "nothing" is not grounds for a teardown.
      {:ok, %{"Driver" => driver}} when driver in [nil, ""] ->
        :ok

      {:ok, %{"Driver" => actual} = network} ->
        with {:ok, %{"Driver" => wanted}} <- attrs(),
             do: keep_or_recreate(name, network, {actual, wanted}, reading)

      {:ok, _network} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Whether this daemon can DRIVE Swarm — i.e. it is a manager.

  Membership in a swarm is not the same question. `LocalNodeState` is `"active"` on a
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

  # Two apps deployed into a new space at once both find its network missing, and the
  # daemon refuses the second create. A bridge is refused with a conflict, an overlay
  # with a 500, so a refused create is settled by whether the network is there now.
  #
  # A bridge for a space or for an app's route gets its addresses from HIAB.
  defp create(name, reading) do
    with {:ok, attrs} <- attrs() do
      kind = NetworkRange.kind(name)

      if kind && attrs == @bridge,
        do: NetworkRange.create(name, kind, reading),
        else: create_with(name, attrs)
    end
  end

  defp create_with(name, attrs) do
    with {:error, reason} <- Client.post("/networks/create", Map.put(attrs, "Name", name)),
         :not_found <- inspect_network(name) do
      {:error, create_failure(name, reason)}
    else
      {:ok, _created_or_found} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # What dockerd says when its address pools have no subnet left for another network: the
  # first on Docker 27.5.1, the second on older releases.
  @out_of_addresses [
    "all predefined address pools have been fully subnetted",
    "could not find an available, non-overlapping IPv4 address pool"
  ]

  @address_pools_doc "https://github.com/austinkregel/homelab-in-a-box/blob/main/docs/" <>
                       "networking.md#when-docker-runs-out-of-network-addresses"

  defp create_failure(name, {:http_error, _status, %{"message" => message}} = reason)
       when is_binary(message) do
    if Enum.any?(@out_of_addresses, &String.contains?(message, &1)),
      do: {:no_addresses_left, name, message, @address_pools_doc},
      else: {:network_create_failed, reason}
  end

  defp create_failure(_name, reason), do: {:network_create_failed, reason}

  @doc """
  The ones of `names`, route networks, that there are no addresses for now, and why
  (`NetworkRange.without_room/1`). `:none` too where Docker chooses the addresses: it only
  says so when it is asked for a network.
  """
  @spec without_room([String.t()]) :: :none | {[String.t()], String.t()}
  def without_room(names) do
    case attrs() do
      {:ok, @bridge} ->
        NetworkRange.without_room(names)

      {:ok, _overlay} ->
        :none

      {:error, reason} ->
        {names, swarm_unknown(reason)}
    end
  end

  @doc """
  Has the range that `HOMELAB_NETWORK_RANGE` names saved (`NetworkRange.settle/1`), without
  waiting for the host's routes. Nothing is done where Docker chooses the addresses.
  """
  @spec settle_range() :: :ok | {:error, String.t()}
  def settle_range do
    with true <- NetworkRange.pending?(), {:ok, @bridge} <- attrs() do
      NetworkRange.settle(:known)
    else
      {:error, reason} -> {:error, swarm_unknown(reason)}
      _settled_or_overlay -> :ok
    end
  end

  defp swarm_unknown(reason),
    do: "Docker does not say whether it is part of a swarm: #{inspect(reason)}"

  @doc "The page that says how to give Docker more addresses."
  @spec address_pools_doc() :: String.t()
  def address_pools_doc, do: @address_pools_doc

  @doc """
  The names of every container on `name`, running or stopped. The network's own inspect
  lists the running ones only.
  """
  @spec containers(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def containers(name) do
    with {:ok, containers} <- list_containers(name),
         do: {:ok, Enum.map(containers, &container_name/1)}
  end

  defp list_containers(name) do
    filters = URI.encode_www_form(Jason.encode!(%{"network" => [name]}))

    case Client.get("/containers/json?all=true&filters=#{filters}") do
      {:ok, containers} when is_list(containers) ->
        {:ok, containers}

      {:ok, other} ->
        {:error, {:unexpected_containers_body, other}}

      {:error, reason} ->
        {:error, {:network_containers_unknown, name, reason}}
    end
  end

  @doc """
  The ids of everything that is on `name`: its containers, running or stopped, and the
  Swarm services whose spec names it.

  A service is asked for by its spec and not found by its containers: those are on other
  nodes too, and one of a task that has ended keeps the networks it ran with.
  """
  @spec workloads_on(String.t()) :: {:ok, MapSet.t(String.t())} | {:error, term()}
  def workloads_on(name) do
    with {:ok, containers} <- list_containers(name),
         {:ok, services} <- services_on(name),
         do: {:ok, MapSet.new(Enum.map(containers, & &1["Id"]) ++ services)}
  end

  @typedoc """
  A container or a Swarm service: whether it is on the network asked about (`on?`), and
  every network it is on. `names`, in lower case, are the names it has there; those of
  a container are complete, and `runs_with` is known, once `describe/2` has read it.
  `runs_with` are the values of its environment, its command and its entrypoint.

  `previous_labels` are those a Swarm service had before its latest update, nil for a
  container and a service without one. While it is `updating?`, Swarm goes back to them by
  itself when a new task fails.

  A container that is not `running?` is `down?` unless it comes up again by itself: Docker is
  restarting it, or it is paused.
  """
  @type workload :: %{
          id: String.t(),
          kind: :container | :service,
          labels: map(),
          previous_labels: map() | nil,
          updating?: boolean(),
          running?: boolean(),
          down?: boolean(),
          on?: boolean(),
          networks: [String.t()],
          names: [String.t()],
          runs_with: [String.t()] | nil
        }

  @doc """
  Every container, running or stopped, and every Swarm service, as `name` sees it. A Swarm
  service counts as running.
  """
  @spec survey(String.t()) :: {:ok, [workload()]} | {:error, term()}
  def survey(name) do
    with {:ok, containers} <- list_all_containers(),
         {:ok, services} <- service_specs(name),
         {:ok, network_names} <- network_names(services) do
      {:ok,
       Enum.map(containers, &container_workload(&1, name)) ++
         Enum.map(services, fn {service, aliases} ->
           service_workload(service, aliases, network_names)
         end)}
    end
  end

  # By id, which is how a service names a network.
  defp network_names([]), do: {:ok, %{}}

  defp network_names(_services) do
    case Client.get("/networks") do
      {:ok, networks} when is_list(networks) -> {:ok, Map.new(networks, &{&1["Id"], &1["Name"]})}
      {:ok, other} -> {:error, {:unexpected_networks_body, other}}
      {:error, reason} -> {:error, {:networks_unlisted, reason}}
    end
  end

  defp list_all_containers do
    case Client.get("/containers/json?all=true") do
      {:ok, containers} when is_list(containers) -> {:ok, containers}
      {:ok, other} -> {:error, {:unexpected_containers_body, other}}
      {:error, reason} -> {:error, {:containers_unlisted, reason}}
    end
  end

  defp container_workload(container, network) do
    networks = Map.keys(get_in(container, ["NetworkSettings", "Networks"]) || %{})

    %{
      id: container["Id"],
      kind: :container,
      labels: container["Labels"] || %{},
      previous_labels: nil,
      updating?: false,
      running?: container["State"] == "running",
      down?: container["State"] in ["created", "exited", "dead"],
      on?: network in networks,
      networks: networks,
      names: downcased([container_name(container)]),
      runs_with: nil
    }
  end

  defp service_workload(%{"ID" => id, "Spec" => spec} = service, aliases, network_names) do
    container = get_in(spec, ["TaskTemplate", "ContainerSpec"]) || %{}
    attached = List.wrap(get_in(spec, ["TaskTemplate", "Networks"]))

    %{
      id: id,
      kind: :service,
      labels: spec["Labels"] || %{},
      previous_labels: get_in(service, ["PreviousSpec", "Labels"]),
      updating?: get_in(service, ["UpdateStatus", "State"]) == "updating",
      running?: true,
      down?: false,
      on?: aliases != nil,
      networks: for(%{"Target" => id} <- attached, do: Map.get(network_names, id, id)),
      names: downcased([spec["Name"] | List.wrap(aliases)]),
      runs_with:
        env_values(container["Env"]) ++
          List.wrap(container["Command"]) ++ List.wrap(container["Args"])
    }
  end

  @doc """
  The `workloads` of `survey/1` by id, each with every name it has on `name` and what it
  runs with. One that was removed since is left out.
  """
  @spec describe(String.t(), [workload()]) ::
          {:ok, %{String.t() => workload()}} | {:error, term()}
  def describe(name, workloads) do
    Enum.reduce_while(workloads, {:ok, %{}}, fn workload, {:ok, described} ->
      case describe_one(name, workload) do
        {:ok, workload} -> {:cont, {:ok, Map.put(described, workload.id, workload)}}
        :gone -> {:cont, {:ok, described}}
        {:error, reason} -> {:halt, {:error, {:container_unreadable, workload.id, reason}}}
      end
    end)
  end

  defp describe_one(_network, %{kind: :service} = service), do: {:ok, service}

  defp describe_one(network, %{kind: :container} = workload) do
    case Client.get("/containers/#{workload.id}/json") do
      {:ok, %{} = container} -> {:ok, describe_container(workload, container, network)}
      {:error, {:not_found, _body}} -> :gone
      {:error, reason} -> {:error, reason}
    end
  end

  # `DNSNames` is there from Docker 25 on, and has the aliases in it.
  defp describe_container(workload, container, network) do
    endpoint = get_in(container, ["NetworkSettings", "Networks", network]) || %{}
    config = container["Config"] || %{}

    %{
      workload
      | names:
          downcased(
            workload.names ++ List.wrap(endpoint["DNSNames"]) ++ List.wrap(endpoint["Aliases"])
          ),
        runs_with:
          env_values(config["Env"]) ++
            List.wrap(config["Cmd"]) ++ List.wrap(config["Entrypoint"])
    }
  end

  defp downcased(names),
    do: for(name <- names, name not in [nil, ""], uniq: true, do: String.downcase(name))

  defp env_values(env) do
    for variable <- List.wrap(env),
        [_key, value] <- [String.split(variable, "=", parts: 2)],
        do: value
  end

  defp services_on(name) do
    with {:ok, services} <- service_specs(name),
         do: {:ok, for({service, aliases} <- services, aliases != nil, do: service["ID"])}
  end

  # Every service, each with its aliases on the network, nil for one that is not on it.
  defp service_specs(name) do
    case Client.get("/services") do
      {:ok, []} ->
        {:ok, []}

      {:ok, services} when is_list(services) ->
        with {:ok, id} <- network_id(name),
             do: {:ok, Enum.map(services, &{&1, aliases_on(&1, [name, id])})}

      {:ok, other} ->
        {:error, {:unexpected_service_list, other}}

      # What Docker answers on a node that is not a Swarm manager.
      {:error, {:http_error, 503, _body}} ->
        {:ok, []}

      {:error, reason} ->
        {:error, {:services_unlisted, reason}}
    end
  end

  # A service names a network by the id Docker resolved when it was created.
  defp aliases_on(service, networks) do
    service
    |> get_in(["Spec", "TaskTemplate", "Networks"])
    |> List.wrap()
    |> Enum.filter(&(&1["Target"] in networks))
    |> case do
      [] -> nil
      attached -> Enum.flat_map(attached, &List.wrap(&1["Aliases"]))
    end
  end

  defp network_id(name) do
    case inspect_network(name) do
      {:ok, %{"Id" => id}} -> {:ok, id}
      {:ok, other} -> {:error, {:unexpected_network_body, other}}
      :not_found -> {:ok, name}
      {:error, reason} -> {:error, {:network_unreadable, name, reason}}
    end
  end

  defp container_name(%{"Names" => ["/" <> name | _]}), do: name
  defp container_name(%{"Id" => id}), do: id

  @doc """
  Removes a network nothing is on. Gone already is done.

  `{:error, {:network_in_use, name, containers}}` when a container is on it, running or
  stopped, and the network stays: a stopped container cannot start once a network it is on
  is gone. Swarm refuses to remove a network a service uses, which comes back as
  `{:network_remove_failed, name, reason}`.
  """
  @spec remove_unused(String.t()) :: :ok | {:error, term()}
  def remove_unused(name) do
    case containers(name) do
      {:ok, []} -> remove(name)
      {:ok, names} -> {:error, {:network_in_use, name, names}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The names of the networks whose name starts with `prefix`."
  @spec names_starting(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def names_starting(prefix) do
    filters = URI.encode_www_form(Jason.encode!(%{"name" => [prefix]}))

    case Client.get("/networks?filters=#{filters}") do
      {:ok, networks} when is_list(networks) ->
        {:ok, networks |> Enum.map(& &1["Name"]) |> Enum.filter(&String.starts_with?(&1, prefix))}

      {:ok, other} ->
        {:error, {:unexpected_networks_body, other}}

      {:error, reason} ->
        {:error, {:networks_unlisted, reason}}
    end
  end

  defp keep_or_recreate(_name, _network, {driver, driver}, _reading), do: :ok

  defp keep_or_recreate(name, network, {actual, wanted}, reading) do
    case attached_containers(network) do
      [] ->
        Logger.warning(
          "Network #{name} has driver #{actual} but this daemon needs #{wanted}; " <>
            "nothing is attached to it, so recreating it."
        )

        with :ok <- remove(name), do: create(name, reading)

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

  @doc "Whether the network `name` exists."
  @spec exists?(String.t()) :: {:ok, boolean()} | {:error, term()}
  def exists?(name) do
    case inspect_network(name) do
      {:ok, _network} -> {:ok, true}
      :not_found -> {:ok, false}
      {:error, reason} -> {:error, reason}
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
  explicitly in `FIREWALL_OUTBOUND_SUBNETS`. Read from the daemon rather than assumed: a
  network keeps the addresses it was made with, and Docker picks those of an overlay.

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
