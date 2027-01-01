defmodule Homelab.Orchestrators.DockerEngine do
  @moduledoc """
  Plain Docker Engine implementation of the Orchestrator behaviour.

  Uses the container API directly — no Swarm mode required. Ideal for
  local development where `docker swarm init` would interfere with
  other projects on the same machine.

  Containers are identified by their service name and labeled with
  `homelab.managed=true` for safe filtering during reconciliation.
  """

  @behaviour Homelab.Behaviours.Orchestrator

  alias Homelab.Docker.Client
  alias Homelab.Docker.ContainerReplace
  alias Homelab.Docker.Image
  alias Homelab.Docker.LogConfig
  alias Homelab.Docker.LogStream
  alias Homelab.Docker.Network
  alias Homelab.Deployments.Access
  alias Homelab.Deployments.GpuSpec
  alias Homelab.Deployments.ImageOrigin

  @impl true
  def driver_id, do: "docker_engine"

  @impl true
  def display_name, do: "Docker Engine"

  @impl true
  def description, do: "Standalone containers — no Swarm required"

  # Docker gives the default route to whichever endpoint attached last at equal priority,
  # and the route network always attaches last. Anything above the default 0 outranks it.
  @primary_gw_priority 100

  # `GwPriority` landed in Engine 28.0. Older daemons drop the field without erroring.
  @gw_priority_min_api {1, 48}

  @on_failure %{"Name" => "on-failure", "MaximumRetryCount" => 3}

  @impl true
  # Pull FIRST, then ensure the network immediately before create. The image pull
  # can take tens of seconds; doing `ensure_network` before it left a wide window
  # in which the freshly-created (empty) network could be removed — by a racing
  # cleanup, a sibling deploy's rollback, or a prune — before the container ever
  # attached, surfacing as "network <name> not found" at create time. Ensuring the
  # network right before the create closes that window.
  def deploy(%{set_aside: %{}} = spec) do
    with {:ok, spec} <- image_on_host(spec),
         {:ok, spec} <- LogConfig.put(spec),
         :ok <- ensure_network(spec.network) do
      deploy_beside_set_aside(spec, build_container_payload(spec))
    end
  end

  def deploy(spec) do
    with {:ok, spec} <- image_on_host(spec),
         :ok <- recover_interrupted_replace(spec),
         :ok <- give_current_name(spec),
         {:ok, spec} <- LogConfig.put(spec),
         :ok <- ensure_network(spec.network) do
      body = build_container_payload(spec)

      case create_named(spec.service_name, body) do
        {:ok, id} -> start_created(id, spec)
        {:error, {:conflict, _}} -> replace(spec, body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # A container that never started is removed rather than left holding the name: the
  # deployment's row does not name it, so nothing else would ever clear it, and the next
  # deploy would take it for the container to replace.
  defp start_created(id, spec),
    do: ContainerReplace.start_created(id, &attach_then_start(&1, spec))

  defp create_named(name, body), do: ContainerReplace.create_named(name, body)

  # --- Replacing a running container ---
  #
  # A name conflict is what EVERY redeploy hits: the previous container for this
  # deployment still holds the name. It is kept until its replacement is proven, and the
  # two never run at the same time, because they mount the same data: see
  # `Homelab.Docker.ContainerReplace`. The new container joins its networks before it
  # starts (`attach_then_start/2`).
  #
  # Docker keeps a container's id across stop, rename and start, so the id the
  # deployment row holds keeps naming the previous container throughout.
  defp replace(spec, body) do
    ContainerReplace.replace(
      spec.service_name,
      fn -> create_named(spec.service_name, body) end,
      &attach_then_start(&1, spec),
      restarts_allowed: Map.get(spec, :restarts_allowed)
    )
  end

  # A replace that never finished leaves this deployment's previous container set aside
  # (`ContainerReplace.recover_interrupted/2`). A container under that name that belongs
  # to another deployment is left alone.
  defp recover_interrupted_replace(spec) do
    case deployment_label(spec) do
      nil ->
        :ok

      deployment_id ->
        ContainerReplace.recover_interrupted(spec.service_name, owner(deployment_id))
    end
  end

  # The name is what finds the container to replace. It is made of the space's slug, and one
  # that was changed since would leave this deployment's container running under the old name
  # beside the new one, on the same data. A container that HIAB did not make for this
  # deployment keeps its name.
  defp give_current_name(%{replaces: id, service_name: name} = spec) when is_binary(id) do
    case Client.get("/containers/#{id}/json") do
      {:ok, %{"Id" => id} = container} ->
        if container_deployment(container) == deployment_label(spec),
          do: ContainerReplace.ensure_named(id, name),
          else: :ok

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, {:not_found, _}} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp give_current_name(_spec), do: :ok

  defp owner(deployment_id), do: {"homelab.deployment_id", deployment_id}

  defp deployment_label(spec), do: get_in(spec, [:labels, "homelab.deployment_id"])

  defp container_deployment(container),
    do: get_in(container, ["Config", "Labels", "homelab.deployment_id"])

  # --- Setting a container, or a whole stack, aside ---
  #
  # A network-namespace stack is replaced as one unit (see
  # `Homelab.Deployments.ReleaseSteps.SetAsideStack`). Stopping its donor ends the
  # namespace every child joined: a child keeps running with only its loopback
  # interface, and starting the donor again gives it a new namespace that a child joins
  # only by being started again. Re-creating the donor mints a new id the old children
  # can never join at all. So the old donor and old children are all set aside before
  # the first new container is created, kept until every new member is proven, and
  # brought back together, donor first, if any member fails.
  #
  # Setting aside is the first step of `replace/2` on its own, minus the removal at the
  # end: stop, restart policy `no`, rename to `ContainerReplace.previous_name/1`. Each
  # container's record (`set_aside_record/1`) is read and kept by the caller before
  # anything is stopped, so its original name, restart policy and running state survive a
  # crash part way through.

  @impl true
  def set_aside_record(id) do
    case Client.get("/containers/#{id}/json") do
      {:ok,
       %{
         "Id" => full_id,
         "Name" => name,
         "HostConfig" => %{"RestartPolicy" => %{} = restart_policy}
       } = container}
      when is_binary(full_id) ->
        {:ok,
         %{
           "id" => full_id,
           "name" => String.trim_leading(name, "/"),
           "deployment_label" => container_deployment(container),
           "restart_policy" => restart_policy,
           "running" => get_in(container, ["State", "Running"]) == true
         }}

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, {:not_found, _}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def set_aside(%{"id" => id, "name" => name}) do
    with {:ok, _} <- Client.post("/containers/#{id}/stop"),
         :ok <- ContainerReplace.put_restart_policy(id, %{"Name" => "no"}),
         :ok <- ContainerReplace.ensure_named(id, ContainerReplace.previous_name(name)) do
      :ok
    else
      {:error, reason} -> {:error, {:set_aside_failed, id, reason}}
    end
  end

  # Whatever now holds the name is the replacement the stack is not keeping: it carries
  # the same deployment label and is not the container being brought back. So is one the
  # caller says the deploy may have created (`"created"`), which has another name when the
  # slug the name is made of was changed since. Both are removed before the previous
  # container gets its name back, and the previous container is started only if it was
  # running when it was set aside.
  @impl true
  def reinstate(%{"id" => id, "name" => name, "restart_policy" => %{} = restart_policy} = record) do
    with :ok <- remove_created(Map.get(record, "created", []), record),
         :ok <- remove_unproven_holder(name, record),
         :ok <- ContainerReplace.ensure_named(id, name),
         :ok <- ContainerReplace.put_restart_policy(id, restart_policy),
         :ok <- start_if_was_running(id, record["running"]) do
      :ok
    else
      {:error, reason} -> {:error, {:not_reinstated, id, reason}}
    end
  end

  def reinstate(%{"id" => id}), do: {:error, {:not_reinstated, id, :restart_policy_not_recorded}}

  @impl true
  def remove_set_aside(%{"id" => id}) do
    case Client.delete("/containers/#{id}?force=true") do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> :ok
      {:error, reason} -> {:error, {:previous_container_not_removed, id, reason}}
    end
  end

  defp remove_created(refs, %{"id" => id, "deployment_label" => label}) do
    Enum.reduce_while(refs, :ok, fn ref, :ok ->
      with {:ok, %{"Id" => created} = container} when created != id <-
             Client.get("/containers/#{ref}/json"),
           true <- container_deployment(container) == label,
           :ok <- ContainerReplace.remove_new(created) do
        {:cont, :ok}
      else
        {:ok, %{"Id" => ^id}} -> {:cont, :ok}
        false -> {:cont, :ok}
        {:error, {:not_found, _}} -> {:cont, :ok}
        {:ok, other} -> {:halt, {:error, {:unexpected_inspect_body, other}}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp remove_unproven_holder(name, %{"id" => id, "deployment_label" => label}) do
    case Client.get("/containers/#{name}/json") do
      {:error, {:not_found, _}} ->
        :ok

      {:ok, %{"Id" => ^id}} ->
        :ok

      {:ok, %{"Id" => holder} = container} ->
        if container_deployment(container) == label,
          do: ContainerReplace.remove_new(holder),
          else: {:error, {:name_held_by_another_container, name, holder}}

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_if_was_running(id, true) do
    case Client.post("/containers/#{id}/start") do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp start_if_was_running(_id, _was_running), do: :ok

  # The deploy of one member of a stack set aside as above. The name is free, so this
  # creates, starts and proves the new container exactly as a replace does, and removes
  # it again if it is not proven, unless the spec says not to wait (`:await_up`). The
  # previous container is left as it is: bringing it back is the stack's job, because a
  # child can only be started once its donor runs.
  #
  # A container already holding the name is a replacement an earlier attempt at this
  # same deploy created and never proved (the step is re-run after a crash), so it is
  # removed first. One that belongs to another deployment is not touched.
  defp deploy_beside_set_aside(spec, body) do
    with {:ok, new_id} <- create_in_free_name(spec, body) do
      with {:ok, _} <- attach_then_start(new_id, spec),
           :ok <- await_up(new_id, spec) do
        {:ok, new_id}
      else
        {:error, reason} -> ContainerReplace.remove_unproven_new(new_id, reason)
      end
    end
  end

  defp await_up(_id, %{await_up: false}), do: :ok

  defp await_up(id, spec) do
    ContainerReplace.await_proven(id,
      timeout_ms: spec[:await_up],
      restarts_allowed: spec[:restarts_allowed]
    )
  end

  defp create_in_free_name(spec, body) do
    case {create_named(spec.service_name, body), deployment_label(spec)} do
      {{:error, {:conflict, _}}, label} when is_binary(label) ->
        with :ok <- ContainerReplace.remove_unproven(spec.service_name, owner(label)) do
          create_named(spec.service_name, body)
        end

      {result, _label} ->
        result
    end
  end

  # Every network is joined BEFORE the container starts. The order is the whole point.
  #
  # `/containers/create` attaches exactly one network — the `NetworkMode` one — so a
  # multi-homed workload has to join the rest through `/networks/<n>/connect`. Those
  # calls used to come AFTER `/containers/<id>/start`, which put a routed container on
  # the network Traefik reads it on only after it was already running.
  #
  # That window is not theoretical and it is not brief enough to ignore. Traefik's docker
  # provider builds its configuration from the container START event: it inspects the
  # container, looks for the network named in `traefik.docker.network`, and when that
  # network is not among the container's yet it falls back to "first available" — the
  # tenant network, which Traefik has no interface on. The later `/connect` is not a
  # container event, so nothing rebuilds the configuration, and the backend address stays
  # wrong until some unrelated container event happens to trigger a rebuild. The symptom
  # is a gateway timeout on an app whose container is healthy and correctly attached, with
  # only a warning in Traefik's log to say so:
  #
  #     Could not find network named "homelab_route_<id>" for container "/<name>".
  #     Defaulting to first available network ("homelab_tenant_<tenant>").
  #
  # A created-but-unstarted container can be connected to a network — the endpoint is
  # recorded and applied when it starts — and Traefik's provider lists RUNNING containers,
  # so it cannot observe the container until every attach is already done. Doing the work
  # here rather than one call later is what makes the race unrepresentable instead of
  # merely unlikely.
  #
  # This is also what the Swarm driver has always done: `build_networks/1` declares the
  # primary, the bridges and the route network together in the service spec, so a Swarm service was
  # never exposed to this. The two drivers now agree.
  defp attach_then_start(id, spec) do
    with :ok <- maybe_connect_routing_network(id, spec),
         {:ok, _} <- Client.post("/containers/#{id}/start") do
      {:ok, id}
    end
  end

  # The container's networks are read before it is removed: once it is gone, nothing
  # says which networks were its. A container that cannot be read is not removed, so the
  # undeploy can be retried with nothing lost.
  @impl true
  def undeploy(service_id) do
    with {:ok, networks} <- container_networks(service_id) do
      _ = Client.post("/containers/#{service_id}/stop")

      case Client.delete("/containers/#{service_id}?force=true") do
        {:ok, _} -> prune_deployment_networks(networks)
        {:error, {:not_found, _}} -> prune_deployment_networks(networks)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl true
  def restart(service_id) do
    case Client.post("/containers/#{service_id}/restart") do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def mounts(service_id) do
    case Client.get("/containers/#{service_id}/json") do
      {:ok, %{"Mounts" => mounts}} when is_list(mounts) ->
        {:ok, Enum.map(mounts, &parse_mount/1)}

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, {:not_found, _}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A volume's `Source` is where its data sits on the host; its name is what mounts it.
  defp parse_mount(%{"Type" => type, "Destination" => target} = mount) do
    %{
      type: type,
      source: if(type == "volume", do: mount["Name"], else: mount["Source"]),
      target: target,
      read_only: mount["RW"] == false
    }
  end

  @impl true
  def pause_record(service_id) do
    case Client.get("/containers/#{service_id}/json") do
      {:ok, %{"Id" => id, "State" => %{"Running" => running}}} ->
        {:ok, %{"id" => id, "running" => running}}

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, {:not_found, _}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The daemon answers once the container has stopped, which takes as long as the
  # container's own stop timeout allows it.
  @pause_timeout_ms 600_000

  @impl true
  def pause(%{"running" => false}), do: :ok

  def pause(%{"id" => id}) do
    case Client.post("/containers/#{id}/stop", nil, receive_timeout: @pause_timeout_ms) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:not_paused, id, reason}}
    end
  end

  @impl true
  def resume(%{"running" => false}), do: :ok

  def resume(%{"id" => id}) do
    case Client.post("/containers/#{id}/start") do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def list_services do
    filters = Jason.encode!(%{"label" => ["homelab.managed=true"]})

    case Client.get("/containers/json?all=true&filters=#{URI.encode(filters)}") do
      {:ok, containers} when is_list(containers) ->
        {:ok, Enum.map(containers, &parse_container_status/1)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def get_service(service_id) do
    case Client.get("/containers/#{service_id}/json") do
      {:ok, container} when is_map(container) ->
        parse_inspect_status(container)

      {:error, {:not_found, _}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def health_check(service_id) do
    case Client.get("/containers/#{service_id}/json") do
      {:ok, %{"State" => %{"Running" => true}}} ->
        {:ok, :healthy}

      {:ok, %{"State" => _}} ->
        {:ok, :unhealthy}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def stats(service_id) do
    case Client.get("/containers/#{service_id}/stats?stream=false") do
      {:ok, data} when is_map(data) ->
        {:ok, parse_stats(data)}

      {:error, {:not_found, _}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def logs(service_id, opts \\ []) do
    tail = Keyword.get(opts, :tail, 100)
    timestamps = if Keyword.get(opts, :timestamps, false), do: "true", else: "false"

    path =
      "/containers/#{service_id}/logs?stdout=true&stderr=true&tail=#{tail}&timestamps=#{timestamps}"

    with {:ok, tty?} <- tty?(service_id),
         {:ok, body} <- Client.get(path) do
      LogStream.parse(body, tty?)
    end
  end

  defp tty?(container_id) do
    case Client.get("/containers/#{container_id}/json") do
      {:ok, %{"Config" => %{"Tty" => tty?}}} when is_boolean(tty?) -> {:ok, tty?}
      {:ok, body} -> {:error, {:unexpected_inspect_body, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def list_networks do
    case Client.get("/networks") do
      {:ok, networks} when is_list(networks) ->
        {:ok, Enum.map(networks, &parse_network/1)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def list_volumes do
    case Client.get("/volumes") do
      {:ok, %{"Volumes" => volumes}} when is_list(volumes) ->
        {:ok, Enum.map(volumes, &parse_volume/1)}

      {:ok, _} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_network(net) do
    %{
      name: net["Name"] || "",
      driver: net["Driver"] || "",
      labels: net["Labels"] || %{}
    }
  end

  defp parse_volume(vol) do
    %{
      name: vol["Name"] || "",
      driver: vol["Driver"] || "",
      labels: vol["Labels"] || %{}
    }
  end

  # Connects the workload container to its extra networks. Only a ROUTED one is attached
  # to a route network, so Traefik can reach it; a `:service` datastore lives on the
  # private app network only and is never publicly reachable. (Cross-app sharing of a
  # datastore is done by multi-homing it onto the consuming app's network.)
  #
  # A host-network container is attached to nothing: it has no endpoint of its own, and
  # `/networks/<n>/connect` on it fails outright ("container sharing network namespace
  # with another container or host cannot be connected to any other network"). There is
  # no route to publish for it either, so there is nothing this would accomplish.
  defp maybe_connect_routing_network(_container_id, %{host_network: true}), do: :ok

  # Nor is a container in ANOTHER container's namespace: the daemon rejects
  # `/networks/<n>/connect` on it with the identical error, for the identical reason.
  # Its route is carried by its donor, which IS attached to a route network — see
  # Homelab.Deployments.Netns.
  defp maybe_connect_routing_network(_container_id, %{netns_child: true}), do: :ok

  # Every result here used to be discarded, and `deploy/1` returned `{:ok, id}` regardless.
  # These two calls are the ones that decide whether Traefik can reach the container at
  # all: a routed app that failed to join its route network deployed "successfully", went `:running`,
  # and served 502s with nothing in any log. Same for a gluetun donor that must be
  # multi-homed so its children's routes resolve.
  #
  # Called on a CREATED, not-yet-started container -- see `attach_then_start/2` for why
  # that ordering is load-bearing rather than incidental.
  defp maybe_connect_routing_network(container_id, spec) do
    # `routing_networks` is the spec's own statement of which networks Traefik must be
    # able to reach this container on. The driver does not infer it from a label.
    networks = Map.get(spec, :bridge_networks, []) ++ Map.get(spec, :routing_networks, [])

    networks
    |> Enum.uniq()
    |> Enum.reduce_while(:ok, fn net, :ok ->
      case connect_network(container_id, net) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:network_attach_failed, net, reason}}}
      end
    end)
  end

  # A 403 "already exists" is the state we asked for, but only once the network confirms
  # it: the same message comes from a dead predecessor's leftover endpoint.
  defp connect_network(container_id, net) do
    with :ok <- ensure_network(net),
         {:ok, _} <- Client.post("/networks/#{net}/connect", %{"Container" => container_id}) do
      :ok
    else
      {:error, {:http_error, 403, body}} = error ->
        if already_exists?(body) and attached?(container_id, net), do: :ok, else: error

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  # Attaches the CONTAINER to the given network — the one Traefik resolves its backend
  # on. Idempotent: the daemon answers 403 "already exists in network" when it is
  # already attached, which is success as far as callers are concerned.
  def publish(container_id, network) when is_binary(container_id) and is_binary(network) do
    with :ok <- ensure_network(network),
         {:ok, _} <- Client.post("/networks/#{network}/connect", %{"Container" => container_id}) do
      :ok
    else
      {:error, {:conflict, _}} -> :ok
      {:error, {:http_error, 403, body}} -> already_attached_or_error(container_id, network, body)
      {:error, reason} -> {:error, {:publish_failed, container_id, network, reason}}
    end
  end

  def publish(_container_id, _network), do: :ok

  @impl true
  # Detaching is what actually severs the route: Traefik loses the backend IP and stops
  # routing. `Force` because the container may be running — that is the whole point.
  #
  # Detaches from THIS network only. A routed workload is multi-homed (its private tenant
  # network plus its route network), and severing its public path must not cut it off from its own
  # datastores.
  def unpublish(container_id, network) when is_binary(container_id) and is_binary(network) do
    case Client.post("/networks/#{network}/disconnect", %{
           "Container" => container_id,
           "Force" => true
         }) do
      {:ok, _} -> :ok
      # Not on the network, or the network/container is gone — already severed.
      {:error, {:not_found, _}} -> :ok
      {:error, {:http_error, 404, _}} -> :ok
      {:error, {:http_error, 403, _}} -> :ok
      {:error, reason} -> already_detached_or_error(container_id, network, reason)
    end
  end

  def unpublish(_container_id, _network), do: :ok

  # The daemon refuses to detach a container that is not on the network with 500, the
  # status a real failure gets, so the container is asked which networks it is on.
  defp already_detached_or_error(container_id, network, reason) do
    case Client.get("/containers/#{container_id}/json") do
      {:ok, %{"NetworkSettings" => %{"Networks" => networks}}}
      when is_map(networks) and not is_map_key(networks, network) ->
        :ok

      _still_on_it_or_unreadable ->
        {:error, {:unpublish_failed, container_id, network, reason}}
    end
  end

  # 403 on connect covers three states, and only one of them is success.
  #
  # A container sharing another's network namespace cannot be attached at all, and
  # swallowing THAT would be the "report success having done nothing" pattern this code
  # exists to avoid. `Deployments.publish_deployment/2` already declines to call this
  # for such a workload; this is the backstop if something else does.
  #
  # The other two both answer "already exists in network", and the message cannot tell
  # them apart. Either this container is on the network — a real no-op — or an endpoint
  # of the same NAME is, left by the container this one replaced. Docker names an
  # endpoint after its container, so a redeploy collides with its own predecessor's
  # leftovers whenever the old container went away without its endpoint. Reading that
  # second case as success is the same silent no-op in a quieter costume: the workload
  # is not on its route network, Traefik resolves no backend, and the release reports a route that
  # 502s. So ask the network who is actually on it rather than trusting the string.
  defp already_attached_or_error(container_id, network, body) do
    cond do
      not already_exists?(body) ->
        {:error, {:publish_failed, container_id, network, {:http_error, 403, body}}}

      attached?(container_id, network) ->
        :ok

      true ->
        reclaim_stale_endpoint(container_id, network, body)
    end
  end

  defp already_exists?(body) do
    body |> error_message() |> String.downcase() =~ "already exists"
  end

  # The network's own `Containers` map is the daemon's answer to "is this attached",
  # as opposed to the error string's. Keyed by full container id; matched loosely
  # because `publish/2` accepts a short id or a name as readily as the full one.
  #
  # An unreadable network answers false: the reclaim below fails closed, so a daemon
  # we cannot question ends as a failed publish rather than a fabricated success.
  defp attached?(container_id, network) do
    case Client.get("/networks/#{network}") do
      {:ok, %{"Containers" => containers}} when is_map(containers) ->
        Enum.any?(containers, fn {id, info} ->
          String.starts_with?(id, container_id) or
            (is_map(info) and info["Name"] == container_id)
        end)

      _ ->
        false
    end
  end

  # Drop the leftover endpoint, then connect again.
  #
  # Disconnect by NAME: the endpoint has no container behind it, so the id we hold does
  # not address it, but the daemon accepts an endpoint name wherever it accepts a
  # container. `Force` is required because a plain disconnect declines an endpoint whose
  # container it cannot find — precisely the state being cleaned up.
  #
  # One attempt, then give up. If the connect still fails the endpoint was never the
  # obstacle, and retrying would only postpone the rollback that should already be
  # running.
  defp reclaim_stale_endpoint(container_id, network, body) do
    require Logger

    with {:ok, name} <- endpoint_name(container_id),
         {:ok, _} <-
           Client.post("/networks/#{network}/disconnect", %{
             "Container" => name,
             "Force" => true
           }),
         {:ok, _} <- Client.post("/networks/#{network}/connect", %{"Container" => container_id}) do
      Logger.info(
        "[DockerEngine] cleared a stale #{name} endpoint on #{network} and reattached #{container_id}"
      )

      :ok
    else
      _ ->
        Logger.warning(
          "[DockerEngine] #{container_id} is not on #{network} and its endpoint could not be reclaimed"
        )

        {:error, {:publish_failed, container_id, network, {:stale_endpoint, body}}}
    end
  end

  # The endpoint's name is the container's. Read from the daemon rather than assumed
  # from the id, since that is the only place the two are tied together.
  defp endpoint_name(container_id) do
    case Client.get("/containers/#{container_id}/json") do
      {:ok, %{"Name" => "/" <> name}} when name != "" -> {:ok, name}
      {:ok, %{"Name" => name}} when is_binary(name) and name != "" -> {:ok, name}
      _ -> :error
    end
  end

  # The daemon's error body arrives decoded as `%{"message" => ...}`, so it cannot go
  # through `to_string/1`. Falls back to `inspect/1` for any other shape rather than
  # raising on a body whose only job is to be matched against.
  defp error_message(%{"message" => message}) when is_binary(message), do: message
  defp error_message(body) when is_binary(body), do: body
  defp error_message(body), do: inspect(body)

  # --- Image Management ---

  # `MaximumRetryCount` is only meaningful for `on-failure`; the daemon rejects it as
  # invalid alongside any other policy rather than ignoring it.
  defp build_restart_policy(spec) do
    case Map.get(spec, :restart_policy) || Access.default_restart_policy() do
      "on-failure" -> @on_failure
      name -> %{"Name" => name}
    end
  end

  @doc """
  Gives a running container the default restart policy, live, when it has `on-failure` with
  three attempts, the default up to HIAB 0.1.0-rc.7. A container with any other policy is
  left as it is.

  So is one that is not running. The daemon starts an exited `unless-stopped` container
  when it starts itself, which would run a job that had finished again and again. A stopped
  app gets the default when it is started, because a Start creates its container.
  """
  @spec apply_default_restart_policy(String.t()) :: :ok | {:error, term()}
  def apply_default_restart_policy(id) do
    case Client.get("/containers/#{id}/json") do
      {:ok,
       %{
         "State" => %{"Status" => "running"},
         "HostConfig" => %{"RestartPolicy" => @on_failure}
       }} ->
        ContainerReplace.put_restart_policy(id, %{"Name" => Access.default_restart_policy()})

      {:ok, %{"HostConfig" => %{"RestartPolicy" => %{}}}} ->
        :ok

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def pull(spec) do
    with :ok <- pull_image(spec.image, image_source(spec)) do
      Image.id(spec.image)
    end
  end

  @impl true
  def running_image(container_id, image) do
    case Client.get("/containers/#{container_id}/json") do
      {:ok, %{"Image" => "sha256:" <> _ = image_id, "Config" => %{"Image" => ^image}}} ->
        {:ok, image_id}

      {:ok, %{"Config" => %{"Image" => _other}}} ->
        :other_image

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, {:not_found, _}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A release pulls every image before it stops or replaces anything
  # (`ReleaseSteps.PullImage`) and passes the id it pulled as `:image_id`. Pulling again
  # here would let a registry that fails after that pull fail this deploy after the
  # release had already replaced something. The reference is checked to still name the
  # pulled image, so the container runs the image the release pulled, or the deploy
  # fails before anything is touched.
  #
  # A deploy that keeps the running image (`:keep_image`) runs that image by its id once
  # the reference names another, or none: a tag pulled again since the container was
  # created is a newer version nobody asked this deploy for.
  defp image_on_host(%{image_id: image_id, image: image} = spec) when is_binary(image_id) do
    case {Image.id(image), Map.get(spec, :keep_image, false)} do
      {{:ok, ^image_id}, _keep?} ->
        {:ok, spec}

      {{:ok, _other}, true} ->
        {:ok, %{spec | image: image_id}}

      {{:error, {:image_not_on_host, _image, {:not_found, _}}}, true} ->
        {:ok, %{spec | image: image_id}}

      {{:ok, other}, false} ->
        {:error, {:image_changed_since_pull, image, image_id, other}}

      {{:error, reason}, _keep?} ->
        {:error, reason}
    end
  end

  defp image_on_host(spec) do
    with :ok <- pull_image(spec.image, image_source(spec)), do: {:ok, spec}
  end

  # Whether this spec's image has a registry behind it. A spec that does not say is
  # treated as `:registry` -- fail closed, because the failure mode of guessing
  # `:host_only` is a deploy that reports success while running the wrong image.
  defp image_source(spec), do: Map.get(spec, :image_source, :registry)

  # Images built in the Workbench without the self-hosted registry live only in the
  # local image store and have no registry to pull from, so skip the pull for the
  # local-build namespace.
  defp pull_image("homelab-built/" <> _ = image, _source) do
    require Logger
    Logger.info("[DockerEngine] Using locally-built image #{image} (skipping pull)")
    :ok
  end

  defp pull_image(image, source) do
    require Logger
    Logger.info("[DockerEngine] Pulling image #{image}...")

    opts = Homelab.Docker.RegistryAuth.request_opts(image)

    case Client.post_stream("/images/create?fromImage=#{URI.encode(image)}", opts) do
      :ok ->
        Logger.info("[DockerEngine] Image #{image} pulled successfully")
        :ok

      {:error, reason} ->
        ImageOrigin.after_failed_pull(image, source, reason, "[DockerEngine]")
    end
  end

  # --- Payload Builders ---

  defp build_container_payload(spec) do
    mounts = build_mounts(spec.volumes)
    {exposed_ports, port_bindings} = build_port_config(spec.ports)

    payload = %{
      "Image" => spec.image,
      "Env" => env_to_list(spec.env),
      "Labels" => spec.labels,
      "HostConfig" => %{
        "Memory" => spec.memory_limit,
        "NanoCpus" => spec.cpu_limit,
        "NetworkMode" => spec.network,
        "RestartPolicy" => build_restart_policy(spec),
        "Mounts" => mounts,
        "PortBindings" => port_bindings
      }
    }

    payload
    |> maybe_put_exposed_ports(exposed_ports)
    |> maybe_put_healthcheck(Map.get(spec, :health_check))
    |> maybe_put_user(Map.get(spec, :user))
    |> maybe_put_gpu(Map.get(spec, :gpu))
    |> maybe_put_devices(Map.get(spec, :devices))
    |> maybe_put_capabilities(spec)
    |> maybe_put_sysctls(Map.get(spec, :sysctls))
    |> maybe_put_log_config(Map.get(spec, :log_config))
    |> maybe_put_aliases(spec)
    |> maybe_put_gw_priority(spec)
    |> maybe_put_list("Cmd", Map.get(spec, :command))
    |> maybe_put_list("Entrypoint", Map.get(spec, :entrypoint))
  end

  # What the container may ask the kernel for. Both lists are sent as-is; RuntimeSpec
  # has already normalized the spelling, so the daemon never sees `NET_ADMIN` and
  # `CAP_NET_ADMIN` as two separate grants of the same permission.
  defp maybe_put_capabilities(payload, spec) do
    payload
    |> put_capability_list("CapAdd", Map.get(spec, :capabilities_add))
    |> put_capability_list("CapDrop", Map.get(spec, :capabilities_drop))
  end

  defp put_capability_list(payload, _key, nil), do: payload
  defp put_capability_list(payload, _key, []), do: payload

  defp put_capability_list(payload, key, caps) when is_list(caps),
    do: put_in_host_config(payload, key, caps)

  defp put_capability_list(payload, _key, _caps), do: payload

  # Docker takes sysctl VALUES as strings and rejects an integer outright, which is
  # why RuntimeSpec stringifies rather than trusting whatever the form posted.
  defp maybe_put_sysctls(payload, sysctls) when is_map(sysctls) and map_size(sysctls) > 0,
    do: put_in_host_config(payload, "Sysctls", sysctls)

  defp maybe_put_sysctls(payload, _sysctls), do: payload

  # See `Homelab.Docker.LogConfig`. nil = the daemon's default.
  defp maybe_put_log_config(payload, nil), do: payload

  defp maybe_put_log_config(payload, %{driver: driver, options: options}),
    do: put_in_host_config(payload, "LogConfig", %{"Type" => driver, "Config" => options})

  # Operator-requested device passthrough (/dev/net/tun for a VPN client, a USB dongle
  # for a Zigbee coordinator).
  defp maybe_put_devices(payload, devices) when is_list(devices) and devices != [] do
    append_devices(
      payload,
      Enum.map(devices, fn device ->
        %{
          "PathOnHost" => device["host_path"],
          "PathInContainer" => device["container_path"],
          "CgroupPermissions" => device["permissions"]
        }
      end)
    )
  end

  defp maybe_put_devices(payload, _devices), do: payload

  # `HostConfig.Devices` has TWO producers -- the operator's list and the AMD GPU
  # branch -- and it is a single API key. Writing it with put_in_host_config/3 means
  # whichever runs second silently erases the other: a ROCm workload that also passes
  # a USB dongle would lose /dev/kfd and fail as what looks like a driver bug. Both
  # producers append instead, deduped on the path INSIDE the container (the one Docker
  # actually keys a device on).
  defp append_devices(payload, new_devices) do
    existing = get_in(payload, ["HostConfig", "Devices"]) || []

    put_in_host_config(
      payload,
      "Devices",
      Enum.uniq_by(existing ++ new_devices, & &1["PathInContainer"])
    )
  end

  # nil = let the image's own default apply. Adoption sets these to what the ORIGINAL
  # container ran, which a compose file routinely overrides.
  #
  # [] is sent, not dropped: it is the operator emptying the field (see
  # `Access.effective_entrypoint/1`). The daemon fills in the image's entrypoint only
  # when the key is absent, and keeps an empty one.
  defp maybe_put_list(payload, _key, nil), do: payload
  defp maybe_put_list(payload, key, value) when is_list(value), do: Map.put(payload, key, value)
  defp maybe_put_list(payload, _key, _value), do: payload

  # NetworkMode alone gives the container exactly one name on the network: its own. An
  # adopted container is RENAMED, so its siblings — which reach it by its compose service
  # name — lose it. Aliases are how it keeps answering to what the rest of the stack calls
  # it. They must be set at CREATE time: attaching them later means a window in which the
  # stack's DNS is broken.
  #
  # Not on the host network, though: an alias is a record in a user-defined network's
  # embedded DNS, and the daemon rejects a create carrying one ("network-scoped alias is
  # supported only for containers in user defined networks"). SpecBuilder already drops
  # them for that mode; this makes it unrepresentable rather than merely unbuilt.
  defp maybe_put_aliases(payload, %{host_network: true}), do: payload

  # Same for a container network mode: the daemon rejects a create carrying
  # `NetworkingConfig` alongside it ("conflicting options"), and there is no endpoint to
  # register an alias on anyway. Siblings in one namespace reach each other on
  # `localhost`, not by name.
  defp maybe_put_aliases(payload, %{netns_child: true}), do: payload

  defp maybe_put_aliases(payload, spec) do
    case Map.get(spec, :network_aliases, []) do
      [] -> payload
      aliases -> put_primary_endpoint(payload, spec, %{"Aliases" => aliases})
    end
  end

  # Pins a donor's default route to the tenant network it is created on, so gluetun's
  # kill-switch rules bind to the tunnel's egress and not to the route network. Gated on
  # `bridge_networks`, which only a donor with routed children sets.
  defp maybe_put_gw_priority(payload, %{host_network: true}), do: payload
  defp maybe_put_gw_priority(payload, %{netns_child: true}), do: payload

  defp maybe_put_gw_priority(payload, spec) do
    require Logger

    cond do
      Map.get(spec, :bridge_networks, []) == [] ->
        payload

      gw_priority_supported?() ->
        put_primary_endpoint(payload, spec, %{"GwPriority" => @primary_gw_priority})

      true ->
        Logger.warning(
          "[DockerEngine] Daemon API is older than v1.48; #{spec.service_name} will take its " <>
            "default route from whichever network attached last, not from #{spec.network}"
        )

        payload
    end
  end

  # The create-time endpoint (the `NetworkMode` one) has several producers, so they merge
  # rather than put: whichever ran last would otherwise erase the others.
  defp put_primary_endpoint(payload, spec, fields) do
    endpoints = get_in(payload, ["NetworkingConfig", "EndpointsConfig"]) || %{}
    endpoint = Map.get(endpoints, spec.network, %{})

    Map.put(payload, "NetworkingConfig", %{
      "EndpointsConfig" => Map.put(endpoints, spec.network, Map.merge(endpoint, fields))
    })
  end

  # The daemon's own maximum API version; the client negotiates down to it, never above.
  # An answer we cannot read is treated as unsupported.
  defp gw_priority_supported? do
    case Client.get("/version") do
      {:ok, %{"ApiVersion" => version}} when is_binary(version) ->
        case parse_api_version(version) do
          {:ok, parsed} -> parsed >= @gw_priority_min_api
          :error -> false
        end

      _ ->
        false
    end
  end

  # Both "1.55" and "v1.55" are reported, depending on who is asked.
  defp parse_api_version(version) do
    parsed =
      version
      |> String.trim_leading("v")
      |> String.split(".")
      |> Enum.take(2)
      |> Enum.map(&Integer.parse/1)

    case parsed do
      [{major, ""}, {minor, ""}] -> {:ok, {major, minor}}
      _ -> :error
    end
  end

  # The Engine can pass a device straight through -- the one thing Swarm cannot do at
  # all. The two vendors take entirely different routes to it.
  defp maybe_put_gpu(payload, nil), do: payload

  # NVIDIA goes through the container toolkit's device-request negotiation rather than
  # a raw device node: the driver injects the libraries and the /dev/nvidia* nodes that
  # match the requested capability. `Count: -1` is the API's "every GPU".
  defp maybe_put_gpu(payload, %{vendor: "nvidia"} = gpu) do
    request =
      if GpuSpec.specific_devices?(gpu) do
        %{"Driver" => "nvidia", "DeviceIDs" => GpuSpec.device_ids(gpu)}
      else
        %{"Driver" => "nvidia", "Count" => -1}
      end

    put_in_host_config(payload, "DeviceRequests", [
      Map.put(request, "Capabilities", [["gpu"]])
    ])
  end

  # AMD/ROCm needs no toolkit: the GPU is reachable as two plain device nodes. /dev/kfd
  # is the compute interface and /dev/dri holds the render nodes; ROCm needs BOTH, and a
  # container with only one of them fails in a way that looks like a driver bug.
  #
  # `devices` cannot narrow this on the Engine -- /dev/dri is a directory and passing it
  # passes every render node in it. Narrowing is left to AMD_VISIBLE_DEVICES (set on the
  # spec's env), which the AMD container runtime honors when it is installed. Without
  # that runtime the container simply sees every GPU, which is the documented ROCm
  # behaviour and not something we should pretend to have prevented.
  defp maybe_put_gpu(payload, %{vendor: "amd"}) do
    devices =
      Enum.map(["/dev/kfd", "/dev/dri"], fn path ->
        %{"PathOnHost" => path, "PathInContainer" => path, "CgroupPermissions" => "rwm"}
      end)

    payload
    # Appends rather than sets: the operator's own devices land in the same API key,
    # and a plain put would silently drop whichever list was written first.
    |> append_devices(devices)
    # Without membership of the video/render groups the device nodes are present but
    # unreadable, and ROCm reports "no permission" rather than "no device".
    |> put_in_host_config("GroupAdd", ["video", "render"])
  end

  defp maybe_put_gpu(payload, _gpu), do: payload

  defp put_in_host_config(payload, key, value) do
    Map.update!(payload, "HostConfig", &Map.put(&1, key, value))
  end

  # Preserve an adopted container's uid:gid. Omitted for greenfield deploys so the
  # image's default user applies.
  defp maybe_put_user(payload, user) when is_binary(user) and user != "",
    do: Map.put(payload, "User", user)

  defp maybe_put_user(payload, _user), do: payload

  defp maybe_put_exposed_ports(payload, exposed_ports) when map_size(exposed_ports) > 0 do
    Map.put(payload, "ExposedPorts", exposed_ports)
  end

  defp maybe_put_exposed_ports(payload, _exposed_ports), do: payload

  defp maybe_put_healthcheck(payload, nil), do: payload

  defp maybe_put_healthcheck(payload, healthcheck) when is_map(healthcheck) do
    Map.put(payload, "Healthcheck", healthcheck)
  end

  # The `/<proto>` suffix is part of the KEY the daemon matches on, so ExposedPorts and
  # PortBindings must agree on it. A binding under `27900/tcp` for a container listening
  # on 27900/udp is not a partial success — the daemon accepts it, the container starts,
  # and the UDP socket is simply never reachable from off-box. Nothing errors.
  defp build_port_config(ports) when is_list(ports) and length(ports) > 0 do
    exposed =
      ports
      |> Enum.map(fn p -> {port_key(p), %{}} end)
      |> Map.new()

    bindings =
      ports
      |> Enum.map(fn p ->
        {port_key(p), [host_binding(p)]}
      end)
      |> Map.new()

    {exposed, bindings}
  end

  defp build_port_config(_), do: {%{}, %{}}

  # `HostIp` pins the binding to one interface. Omitting it means 0.0.0.0 — every
  # interface — so an adopted `127.0.0.1:5432:5432` database that was deliberately
  # reachable only from the host was silently republished onto the LAN.
  defp host_binding(port) do
    base = %{"HostPort" => to_string(port.external)}

    case Map.get(port, :host_ip) do
      host_ip when is_binary(host_ip) and host_ip != "" -> Map.put(base, "HostIp", host_ip)
      _ -> base
    end
  end

  # Specs built before UDP support carry no :protocol key at all; those ports are TCP.
  defp port_key(p), do: "#{p.internal}/#{Map.get(p, :protocol) || "tcp"}"

  defp build_mounts(volumes) do
    Enum.map(volumes, fn vol ->
      mount = %{
        "Target" => vol.target,
        "Source" => vol.source,
        "Type" => Map.get(vol, :type, "volume"),
        # Omitting this key means read-write to the daemon, which is how a mount the
        # operator had deliberately made `:ro` came back writable after adoption.
        "ReadOnly" => Map.get(vol, :read_only, false)
      }

      if mount["Type"] == "volume" do
        Map.put(mount, "VolumeOptions", %{})
      else
        mount
      end
    end)
  end

  defp env_to_list(env) when is_map(env) do
    Enum.map(env, fn {key, value} -> "#{key}=#{value}" end)
  end

  # --- Network Management ---

  defp ensure_network(network_name), do: Network.ensure_for_workload(network_name)

  # A container already gone has no networks left to read.
  defp container_networks(service_id) do
    case Client.get("/containers/#{service_id}/json") do
      {:ok, %{"NetworkSettings" => %{"Networks" => %{} = networks}}} ->
        {:ok, Map.keys(networks)}

      {:ok, other} ->
        {:error, {:container_networks_unreadable, service_id, {:unexpected_inspect_body, other}}}

      {:error, {:not_found, _}} ->
        {:ok, []}

      {:error, reason} ->
        {:error, {:container_networks_unreadable, service_id, reason}}
    end
  end

  # Only networks named `*_net` are pruned: the per-deployment `homelab_<tenant>_<app>_net`
  # network was a container's primary network before the tenant network
  # (`SpecBuilder.tenant_network/1`) replaced it, so a container deployed then is still on
  # one. A network another container is on is kept. Every network is tried, and every one
  # that could not be removed is returned.
  defp prune_deployment_networks(network_names) do
    network_names
    |> Enum.filter(&String.ends_with?(&1, "_net"))
    |> Enum.flat_map(fn name ->
      case prune_if_empty(name) do
        :ok -> []
        {:error, reason} -> [{name, reason}]
      end
    end)
    |> case do
      [] -> :ok
      failed -> {:error, {:networks_not_pruned, failed}}
    end
  end

  defp prune_if_empty(name) do
    case Client.get("/networks/#{name}") do
      {:ok, %{"Containers" => containers}} when map_size(containers) == 0 ->
        require Logger
        Logger.info("[DockerEngine] Removing empty deployment network #{name}")
        remove_network(name)

      {:ok, %{"Containers" => %{}}} ->
        :ok

      {:ok, other} ->
        {:error, {:unexpected_network_body, other}}

      {:error, {:not_found, _}} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp remove_network(name) do
    case Client.delete("/networks/#{name}") do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # --- Response Parsers ---

  defp parse_container_status(container) do
    labels = container["Labels"] || %{}
    names = container["Names"] || []
    name = names |> List.first("") |> String.trim_leading("/")

    %{
      id: container["Id"],
      name: name,
      state: map_container_state(container["State"]),
      health: parse_health_string(container["Status"]),
      replicas: if(container["State"] == "running", do: 1, else: 0),
      image: container["Image"] || "",
      labels: labels,
      networks: Map.keys(get_in(container, ["NetworkSettings", "Networks"]) || %{}),
      network_of: network_of(container),
      exit_code: parse_exit_code(container["Status"])
    }
  end

  defp network_of(container) do
    case get_in(container, ["HostConfig", "NetworkMode"]) do
      "container:" <> id -> id
      _own_or_unsaid -> nil
    end
  end

  # `/containers/json` has the exit code only in the Status string: "Restarting (3) 5
  # seconds ago", "Exited (0) 2 hours ago".
  defp parse_exit_code(status) when is_binary(status) do
    case Regex.run(~r/^(?:Restarting|Exited) \((\d+)\)/, status) do
      [_match, code] -> String.to_integer(code)
      nil -> nil
    end
  end

  defp parse_exit_code(_status), do: nil

  defp parse_inspect_status(container) do
    config = container["Config"] || %{}
    state = container["State"] || %{}
    name = (container["Name"] || "") |> String.trim_leading("/")

    with {:ok, started_at} <- run_started_at(state) do
      {:ok,
       %{
         id: container["Id"],
         name: name,
         state: map_inspect_state(state),
         health: parse_health_status(get_in(state, ["Health", "Status"])),
         replicas: if(state["Running"], do: 1, else: 0),
         image: config["Image"] || "",
         labels: config["Labels"] || %{},
         network_of: network_of(container),
         started_at: started_at,
         restarts: container["RestartCount"] || 0,
         # The daemon reports 0 while a run is going.
         exit_code: if(started_at == nil, do: state["ExitCode"]),
         runs: runs(state, container["RestartCount"])
       }}
    end
  end

  # The daemon sets a new `StartedAt` on every start and counts each restart by the restart
  # policy in `RestartCount`.
  defp runs(%{"Running" => true, "StartedAt" => started_at}, restarts),
    do: [{started_at, restarts}]

  defp runs(_state, _restarts), do: []

  # When the current run started. None for a container that is not running, nor for one
  # the daemon is restarting, which it reports as running.
  defp run_started_at(%{"Running" => true, "Restarting" => true}), do: {:ok, nil}

  defp run_started_at(%{"Running" => true, "StartedAt" => started_at})
       when is_binary(started_at) do
    case DateTime.from_iso8601(started_at) do
      {:ok, time, _offset} -> {:ok, time}
      {:error, reason} -> {:error, {:unreadable_start_time, started_at, reason}}
    end
  end

  defp run_started_at(_state), do: {:ok, nil}

  defp map_container_state("running"), do: :running
  defp map_container_state("exited"), do: :stopped
  defp map_container_state("dead"), do: :failed
  defp map_container_state("created"), do: :pending
  defp map_container_state("restarting"), do: :restarting
  defp map_container_state(_), do: :stopped

  defp map_inspect_state(%{"Running" => true}), do: :running
  defp map_inspect_state(%{"Dead" => true}), do: :failed
  defp map_inspect_state(%{"Restarting" => true}), do: :pending
  defp map_inspect_state(_), do: :stopped

  # `/containers/json` reports health inside the human-readable Status string,
  # e.g. "Up 2 minutes (healthy)". `:none` means no healthcheck is defined.
  defp parse_health_string(status) when is_binary(status) do
    cond do
      String.contains?(status, "(healthy)") -> :healthy
      String.contains?(status, "(unhealthy)") -> :unhealthy
      String.contains?(status, "(health: starting)") -> :starting
      true -> :none
    end
  end

  defp parse_health_string(_), do: :none

  defp parse_health_status("healthy"), do: :healthy
  defp parse_health_status("unhealthy"), do: :unhealthy
  defp parse_health_status("starting"), do: :starting
  defp parse_health_status(_), do: :none

  defp parse_stats(data) do
    cpu_percent = calc_cpu_percent(data)
    memory_usage = get_in(data, ["memory_stats", "usage"]) || 0
    memory_limit = get_in(data, ["memory_stats", "limit"]) || 0

    {network_rx, network_tx} =
      (data["networks"] || %{})
      |> Enum.reduce({0, 0}, fn {_iface, stats}, {rx_acc, tx_acc} ->
        rx = Map.get(stats, "rx_bytes", 0) + rx_acc
        tx = Map.get(stats, "tx_bytes", 0) + tx_acc
        {rx, tx}
      end)

    %{
      cpu_percent: cpu_percent,
      memory_usage: memory_usage,
      memory_limit: memory_limit,
      network_rx: network_rx,
      network_tx: network_tx
    }
  end

  defp calc_cpu_percent(%{"cpu_stats" => cpu_stats, "precpu_stats" => precpu_stats}) do
    cpu_usage = cpu_stats["cpu_usage"] || %{}
    precpu_usage = precpu_stats["cpu_usage"] || %{}
    total_delta = (cpu_usage["total"] || 0) - (precpu_usage["total"] || 0)
    system_delta = (cpu_stats["system_cpu_usage"] || 0) - (precpu_stats["system_cpu_usage"] || 0)
    num_cpus = cpu_stats["online_cpus"] || 1

    if system_delta > 0 and num_cpus > 0 do
      total_delta / system_delta * num_cpus * 100
    else
      0.0
    end
  end

  defp calc_cpu_percent(_), do: 0.0
end
