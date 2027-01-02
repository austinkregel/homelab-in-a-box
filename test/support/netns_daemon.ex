defmodule Homelab.Test.NetnsDaemon do
  @moduledoc """
  An in-memory Docker daemon that models shared network namespaces, for driving the real
  `DockerEngine` through real releases.

  A container created with `NetworkMode: container:<id>` joins that container's
  namespace when it starts, and the daemon refuses the start while that container is not
  running ("cannot join network of a non running container"). The namespace a child
  joined lives only as long as that run of the donor: once the donor stops, the child
  keeps running with only its loopback interface, and a donor started again has a new
  namespace that a child only joins by being started again. `connected?/2` answers
  whether a child has its network, which is what `ls /sys/class/net` showing `eth0`
  answers on a real daemon.

  Every start is checked against the containers already running, and any moment at which
  two containers carrying one `homelab.deployment_id` label run together is recorded in
  `overlap/1`. Two donors running at once is one such moment.

  How a created container behaves is planned per deployment with `plan/3`: its health
  statuses in order (`health: ["starting", "unhealthy"]`), a failed create or start, an
  exit `exits_after_ms` after it starts, or a restart by its restart policy
  `restarts_after_ms` after it starts, or one after every `restarts_every_ms` it runs. A
  container whose create carried a `Healthcheck` and has no plan reports `healthy`.

  Inspect reports `StartedAt` and `RestartCount` as Docker does: a start through the API
  sets `StartedAt` and resets `RestartCount` to 0; a restart by the restart policy counts
  one and sets a new `StartedAt`.

  A pull puts the image in the daemon's store under a new image id the first time, and
  keeps that id on every pull after, as a tag whose image has not changed does.
  `retag/2` moves a tag to a new id. `fail_pull/4` makes a registry stop serving an image.

  Every network named exists, each with a subnet of its own, and a container's networks are
  the one it was created on and those it was connected to. `put_on_network/3` makes a
  container look like one created before its deployment had a route network. After
  `without_route_networks/1` a route network exists once it was created, with the addresses
  it was created with. After `without_networks/1` that is so for every network.

  A network is not deleted while a running container is on it.
  """

  import Mox

  alias Homelab.Networking.Cidr

  @doc "Starts an empty daemon."
  def start_link do
    Agent.start_link(fn ->
      %{
        containers: %{},
        next: 1,
        plans: %{},
        overlap: [],
        log: [],
        images: %{},
        next_image: 1,
        pulls: [],
        failing_pulls: %{},
        removed_volumes: [],
        failing_volumes: %{},
        subnets: %{},
        made_networks: nil,
        only_made?: false,
        busy_networks: %{},
        files: %{},
        requests: []
      }
    end)
  end

  @doc "Routes every `Homelab.Mocks.DockerClient` call to `daemon`."
  def stub!(daemon) do
    stub(Homelab.Mocks.DockerClient, :post_stream, fn "/images/create?fromImage=" <> ref, _opts ->
      pull(daemon, URI.decode(ref))
    end)

    stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
      asked(daemon, {:get, path})
      get(daemon, path)
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      asked(daemon, {:post, path})
      post(daemon, String.split(path, ["/", "?"], trim: true), body)
    end)

    stub(Homelab.Mocks.DockerClient, :upload_archive, fn container, dir, tar ->
      asked(daemon, {:put, Path.join("/containers/#{container}/archive", dir)})
      {:ok, [name]} = :erl_tar.table({:binary, tar})
      path = Path.join(dir, to_string(name))
      Agent.update(daemon, &put_in(&1.files[{container, path}], tar))
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn
      "/containers/" <> rest, _opts ->
        [ref | _] = String.split(rest, "?")
        run_hook(daemon, {:delete, ref})
        delete(daemon, ref)

      "/volumes/" <> name, _opts ->
        delete_volume(daemon, name)

      "/networks/" <> name, _opts ->
        delete_network(daemon, name)
    end)

    :ok
  end

  defp asked(daemon, request),
    do: Agent.update(daemon, &%{&1 | requests: [request | &1.requests]})

  @doc """
  The GETs, POSTs and uploads since the last call of this, in order: `{:get, path}`,
  `{:post, path}` and `{:put, path}`.
  """
  def requests(daemon),
    do: Agent.get_and_update(daemon, &{Enum.reverse(&1.requests), %{&1 | requests: []}})

  @doc "The file uploaded to `path` in `container`, or nil."
  def file(daemon, container, path) do
    with tar when tar != nil <- Agent.get(daemon, & &1.files[{container, path}]) do
      {:ok, [{_name, content}]} = :erl_tar.extract({:binary, tar}, [:memory])
      content
    end
  end

  def delete_file(daemon, container, path),
    do: Agent.update(daemon, &%{&1 | files: Map.delete(&1.files, {container, path})})

  @doc "What the daemon answers a GET of `path` with."
  def get(daemon, path)

  def get(_daemon, "/info"), do: {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

  # Not part of a swarm, as `/info` says: Docker answers 503 there.
  def get(_daemon, "/services"),
    do: {:error, {:http_error, 503, %{"message" => "This node is not a swarm manager."}}}

  def get(_daemon, "/version"), do: {:ok, %{"ApiVersion" => "1.47"}}
  def get(_daemon, "/networks?" <> _), do: {:ok, []}

  def get(daemon, "/networks") do
    made = Agent.get(daemon, &(&1.made_networks || %{}))
    {:ok, for({name, subnet} <- made, do: network(name, subnet))}
  end

  def get(daemon, "/networks/" <> name) do
    case made_subnet(daemon, name) do
      :missing -> {:error, {:not_found, %{"message" => "network #{name} not found"}}}
      subnet -> {:ok, network(name, subnet)}
    end
  end

  def get(_daemon, "/volumes"), do: {:ok, %{"Volumes" => []}}

  def get(daemon, "/containers/json?all=true"), do: list_containers(daemon, %{})

  def get(daemon, "/containers/json?all=true&filters=" <> filters),
    do: list_containers(daemon, filters |> URI.decode_www_form() |> Jason.decode!())

  def get(daemon, "/containers/" <> rest) do
    case String.split(rest, "/archive?path=") do
      [container, path] -> get_file(daemon, container, URI.decode_www_form(path))
      [_inspect] -> inspect_container(daemon, String.trim_trailing(rest, "/json"))
    end
  end

  def get(daemon, "/images/" <> rest),
    do: inspect_image(daemon, rest |> String.trim_trailing("/json") |> URI.decode())

  defp get_file(daemon, container, path) do
    case Agent.get(daemon, & &1.files[{container, path}]) do
      nil -> {:error, {:not_found, %{"message" => "Could not find the file #{path}"}}}
      tar -> {:ok, tar}
    end
  end

  defp post(daemon, ["containers", "create", "name=" <> name], body),
    do: run_hook_then_create(daemon, name, body)

  defp post(daemon, ["containers", ref, "stop"], _body) do
    run_stop_hook(daemon, ref)
    stop(daemon, ref)
  end

  defp post(daemon, ["containers", ref, "start"], _body) do
    started = start(daemon, ref)
    run_hook(daemon, {:start, ref})
    started
  end

  defp post(daemon, ["containers", ref, "restart"], _body) do
    run_stop_hook(daemon, ref)
    restart(daemon, ref)
  end

  defp post(daemon, ["containers", ref, "rename", "name=" <> name], _body),
    do: rename(daemon, ref, name)

  defp post(daemon, ["containers", ref, "update"], body), do: update(daemon, ref, body)

  defp post(daemon, ["networks", "create"], %{"Name" => name} = body) do
    [%{"Subnet" => subnet}] = body["IPAM"]["Config"]
    Agent.update(daemon, &put_in(&1.made_networks[name], subnet))
    {:ok, %{"Id" => name}}
  end

  defp post(daemon, ["networks", net, "connect"], %{"Container" => ref}),
    do: change_networks(daemon, ref, &Enum.uniq(&1 ++ [net]))

  defp post(daemon, ["networks", net, "disconnect"], %{"Container" => ref}),
    do: change_networks(daemon, ref, &(&1 -- [net]))

  @doc "How the next container created for `deployment_id` behaves."
  def plan(daemon, deployment_id, plan) do
    key = to_string(deployment_id)

    Agent.update(daemon, fn s ->
      update_in(s.plans, &Map.update(&1, key, [plan], fn p -> p ++ [plan] end))
    end)
  end

  @doc """
  Runs `fun` in the calling process the next time a container is created for
  `deployment_id`, before the create. For acting while a release is inside that step.
  """
  def on_create(daemon, deployment_id, fun),
    do: put_hook(daemon, to_string(deployment_id), fun)

  defp put_hook(daemon, key, fun) do
    Agent.update(
      daemon,
      &Map.update(&1, :hooks, %{key => fun}, fn hooks -> Map.put(hooks, key, fun) end)
    )
  end

  @doc "What the running container `id` reports as its health from now on, in order."
  def put_health(daemon, id, statuses) do
    Agent.update(daemon, fn s ->
      update_in(s.containers[id], &%{&1 | plan: Map.put(&1.plan, :health, statuses), inspects: 0})
    end)
  end

  @doc "Replaces how the container `id` behaves (`plan/3`). A stopped one shows it once started."
  def replan(daemon, id, plan), do: Agent.update(daemon, &put_in(&1.containers[id].plan, plan))

  @doc "The names other than its own that the container `id` answers to on `network`."
  def put_aliases(daemon, id, network, aliases),
    do: Agent.update(daemon, &put_in(&1.containers[id].aliases[network], aliases))

  @doc "`on_create/3` for the next stop or restart of a container of `deployment_id`."
  def on_stop(daemon, deployment_id, fun),
    do: put_hook(daemon, {:stop, to_string(deployment_id)}, fun)

  @doc "`on_create/3` for the next remove of container `id`."
  def on_delete(daemon, id, fun), do: put_hook(daemon, {:delete, id}, fun)

  @doc "Runs `fun` in the calling process after the next start of container `id`."
  def on_start(daemon, id, fun), do: put_hook(daemon, {:start, id}, fun)

  defp run_stop_hook(daemon, ref) do
    with %{labels: labels} <- Agent.get(daemon, &find(&1, ref)),
         do: run_hook(daemon, {:stop, labels["homelab.deployment_id"]})
  end

  defp run_hook(daemon, key) do
    hook =
      Agent.get_and_update(daemon, fn s ->
        hooks = Map.get(s, :hooks, %{})
        {Map.get(hooks, key), Map.put(s, :hooks, Map.delete(hooks, key))}
      end)

    if hook, do: hook.()
  end

  @doc "Makes every remove of container `id` fail with `error`."
  def fail_remove(daemon, id, error) do
    Agent.update(
      daemon,
      &Map.update(&1, :failing_removes, %{id => error}, fn f -> Map.put(f, id, error) end)
    )
  end

  @doc "Lets removes of container `id` succeed again after `fail_remove/3`."
  def allow_remove(daemon, id) do
    Agent.update(daemon, &Map.update(&1, :failing_removes, %{}, fn f -> Map.delete(f, id) end))
  end

  @doc """
  Lets the next `after` pulls of `image` succeed (`after: 0` by default) and fails every
  pull of it from then on with `error`, as a registry that stops serving it would.
  """
  def fail_pull(daemon, image, error, opts \\ []) do
    Agent.update(
      daemon,
      &put_in(&1.failing_pulls[image], {Keyword.get(opts, :after, 0), error})
    )
  end

  @doc "Points `image` at a new image id, as a pull of a tag that has moved would."
  def retag(daemon, image) do
    Agent.update(daemon, fn s ->
      %{
        s
        | images: Map.put(s.images, image, image_id(s.next_image)),
          next_image: s.next_image + 1
      }
    end)
  end

  @doc "The id the daemon's store holds `image` under, or nil."
  def image_id_of(daemon, image), do: Agent.get(daemon, &Map.get(&1.images, image))

  @doc "Every image pull asked of the daemon, in order, whether it succeeded or not."
  def pulls(daemon), do: Agent.get(daemon, &Enum.reverse(&1.pulls))

  @doc """
  Puts container `id` on `network` instead of the network its Traefik label names, and
  makes the label name it.
  """
  def put_on_network(daemon, id, network) do
    Agent.update(daemon, fn s ->
      update_in(s.containers[id], fn c ->
        old = c.labels["traefik.docker.network"]

        %{
          c
          | labels: Map.put(c.labels, "traefik.docker.network", network),
            networks: (c.networks -- [old]) ++ [network]
        }
      end)
    end)
  end

  @doc "Adds a running container that no deployment made, on `networks`."
  def put_container(daemon, id, name, networks) do
    host_config = %{
      "NetworkMode" => hd(networks),
      "RestartPolicy" => %{"Name" => "unless-stopped", "MaximumRetryCount" => 0}
    }

    Agent.update(daemon, fn s ->
      {_, s} = add_container(s, name, %{"HostConfig" => host_config}, %{})
      {container, containers} = Map.pop!(s.containers, "c#{s.next - 1}")

      container = %{
        container
        | id: id,
          networks: networks,
          state: "running",
          started_at: DateTime.utc_now()
      }

      %{s | containers: Map.put(containers, id, container)}
    end)
  end

  @doc "Gives container `id` exactly `labels`."
  def put_labels(daemon, id, labels),
    do: Agent.update(daemon, &put_in(&1.containers[id].labels, labels))

  @doc "Puts container `id` on exactly `networks`, with its labels as they are."
  def set_networks(daemon, id, networks),
    do: Agent.update(daemon, &put_in(&1.containers[id].networks, networks))

  @doc """
  Where Traefik would send the traffic of the route `name`: the address, on the network its
  label names, of each running container whose labels define it. One that is not on that
  network has none.
  """
  def backends(daemon, name) do
    for %{state: "running", labels: labels, networks: networks} <-
          Map.values(Agent.get(daemon, & &1.containers)),
        Enum.any?(Map.keys(labels), &String.contains?(&1, ".services.#{name}.")),
        network = labels["traefik.docker.network"],
        network in networks,
        do: address_in(made_subnet(daemon, network))
  end

  @doc """
  Has no route network exist until it is created. Containers that are on one keep its name,
  so they belong on another network first (`put_on_network/3`).
  """
  def without_route_networks(daemon), do: Agent.update(daemon, &%{&1 | made_networks: %{}})

  @doc "Has no network exist until it is created."
  def without_networks(daemon),
    do: Agent.update(daemon, &%{&1 | made_networks: %{}, only_made?: true})

  @doc """
  The networks created since `without_route_networks/1` or `without_networks/1`, with their
  subnets.
  """
  def made_networks(daemon), do: Agent.get(daemon, & &1.made_networks)

  @doc "Makes `network` as somebody else would, such as an operator."
  def make_network(daemon, network),
    do: Agent.update(daemon, &put_in(&1.made_networks[network], "10.99.0.0/16"))

  @doc "Refuses the next `times` deletes of `network`, as while a container on it stops."
  def busy_network(daemon, network, times),
    do: Agent.update(daemon, &put_in(&1.busy_networks[network], times))

  defp delete_network(daemon, name) do
    Agent.get_and_update(daemon, fn s ->
      left = Map.get(s.busy_networks, name, 0)

      used? =
        Enum.any?(Map.values(s.containers), &(&1.state == "running" and name in &1.networks))

      if left > 0 or used? do
        message = "network #{name} has active endpoints"
        s = put_in(s.busy_networks[name], max(left - 1, 0))
        {{:error, {:http_error, 403, %{"message" => message}}}, s}
      else
        {{:ok, ""}, %{s | made_networks: s.made_networks && Map.delete(s.made_networks, name)}}
      end
    end)
  end

  defp network(name, subnet) do
    %{
      "Name" => name,
      "Driver" => "bridge",
      "Containers" => %{},
      "IPAM" => %{"Config" => [%{"Subnet" => subnet}]}
    }
  end

  defp made_subnet(daemon, "homelab_route_" <> _id = name) do
    case Agent.get(daemon, & &1.made_networks) do
      # In the half of the range for apps (`NetworkRange`).
      nil -> "172.16.#{number(daemon, name)}.0/26"
      made -> Map.get(made, name, :missing)
    end
  end

  defp made_subnet(daemon, name) do
    case Agent.get(daemon, & &1) do
      %{only_made?: true, made_networks: made} -> Map.get(made, name, :missing)
      _every_one_exists -> "10.#{number(daemon, name)}.0.0/16"
    end
  end

  defp address_in(subnet) do
    {:ok, {first, _length}} = Cidr.parse(subnet)
    Cidr.format_address(first + 7)
  end

  defp number(daemon, name) do
    Agent.get_and_update(daemon, fn s ->
      number = Map.get(s.subnets, name, map_size(s.subnets) + 1)
      {number, put_in(s.subnets[name], number)}
    end)
  end

  @doc "Stops a container, as `docker stop` would."
  def stop_container(daemon, id), do: stop(daemon, id)

  @doc "Has container `id` in `state`, such as `\"restarting\"` between two exits."
  def put_state(daemon, id, state),
    do: Agent.update(daemon, &put_in(&1.containers[id].state, state))

  @doc """
  Every container, as `%{id, name, state, network_mode, deployment_id, restart_policy,
  networks, image}`.
  """
  def containers(daemon) do
    daemon
    |> Agent.get_and_update(fn s ->
      s = %{s | containers: Map.new(s.containers, fn {id, c} -> {id, settle(c)} end)}
      {s.containers, s}
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.seq)
    |> Enum.map(fn c ->
      %{
        id: c.id,
        name: c.name,
        state: c.state,
        network_mode: c.network_mode,
        deployment_id: c.labels["homelab.deployment_id"],
        restart_policy: c.restart_policy,
        networks: c.networks,
        image: c.image
      }
    end)
  end

  @doc "The container named `name`, or nil."
  def named(daemon, name), do: Enum.find(containers(daemon), &(&1.name == name))

  @doc """
  True when the container is running inside a live namespace: its own, or for a child,
  the one its donor is running with now.
  """
  def connected?(daemon, id) do
    Agent.get(daemon, fn s ->
      case s.containers[id] do
        %{state: "running", joined: nil} ->
          true

        %{state: "running", joined: {donor_id, run}} ->
          match?(%{state: "running", run: ^run}, s.containers[donor_id])

        _ ->
          false
      end
    end)
  end

  @doc "Moments two containers of one deployment were running at once."
  def overlap(daemon), do: Agent.get(daemon, & &1.overlap)

  @doc "Makes every delete of the volume `name` fail with `error`."
  def fail_volume_delete(daemon, name, error),
    do: Agent.update(daemon, &put_in(&1.failing_volumes[name], error))

  @doc "The volumes that were deleted, in order."
  def removed_volumes(daemon), do: Agent.get(daemon, &Enum.reverse(&1.removed_volumes))

  defp delete_volume(daemon, name) do
    Agent.get_and_update(daemon, fn s ->
      case s.failing_volumes do
        %{^name => error} -> {error, s}
        _ -> {{:ok, ""}, %{s | removed_volumes: [name | s.removed_volumes]}}
      end
    end)
  end

  @doc "Every start, stop and remove, in order, as `{action, id}`."
  def log(daemon), do: Agent.get(daemon, &Enum.reverse(&1.log))

  # --- handlers --------------------------------------------------------------

  defp find(s, ref) do
    Enum.find(Map.values(s.containers), &(&1.id == ref or &1.name == ref))
  end

  defp not_found, do: {:error, {:not_found, %{"message" => "No such container"}}}

  defp image_id(n), do: "sha256:image#{n}"

  defp pull(daemon, image) do
    Agent.get_and_update(daemon, fn s ->
      s = %{s | pulls: [image | s.pulls]}

      case Map.get(s.failing_pulls, image) do
        {0, error} ->
          {{:error, error}, s}

        {remaining, error} ->
          s = put_in(s.failing_pulls[image], {remaining - 1, error})
          {:ok, store_image(s, image)}

        nil ->
          {:ok, store_image(s, image)}
      end
    end)
  end

  defp store_image(%{images: %{} = images} = s, image) when is_map_key(images, image), do: s

  defp store_image(s, image) do
    %{s | images: Map.put(s.images, image, image_id(s.next_image)), next_image: s.next_image + 1}
  end

  defp inspect_image(daemon, image) do
    case image_id_of(daemon, image) do
      nil -> {:error, {:not_found, %{"message" => "No such image: #{image}"}}}
      id -> {:ok, %{"Id" => id, "RepoTags" => [image]}}
    end
  end

  defp list_containers(daemon, filters) do
    {:ok,
     for c <- Map.values(Agent.get(daemon, & &1.containers)), listed?(c, filters) do
       %{
         "Id" => c.id,
         "Names" => ["/" <> c.name],
         "State" => c.state,
         "Status" => "",
         "Image" => c.image,
         "Labels" => c.labels,
         "HostConfig" => %{"NetworkMode" => c.network_mode},
         "NetworkSettings" => %{"Networks" => Map.new(c.networks, &{&1, %{}})}
       }
     end}
  end

  defp listed?(c, filters) do
    Enum.all?(filters, fn
      {"network", networks} ->
        Enum.any?(networks, &(&1 in c.networks))

      {"label", labels} ->
        Enum.all?(labels, fn label ->
          [key, value] = String.split(label, "=", parts: 2)
          c.labels[key] == value
        end)
    end)
  end

  defp change_networks(daemon, ref, change) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil -> {not_found(), s}
        c -> {{:ok, %{}}, update_in(s.containers[c.id].networks, change)}
      end
    end)
  end

  defp inspect_container(daemon, ref) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil ->
          {not_found(), s}

        c ->
          c = settle(c)
          s = put_in(s.containers[c.id], %{c | inspects: c.inspects + 1})
          {{:ok, inspect_body(c)}, s}
      end
    end)
  end

  # What the container's plan says has happened to its run by now.
  defp settle(%{state: "running", started_at: %DateTime{} = started_at, plan: plan} = c) do
    ran_ms = DateTime.diff(DateTime.utc_now(), started_at, :millisecond)

    cond do
      is_integer(plan[:exits_after_ms]) and ran_ms >= plan.exits_after_ms ->
        %{c | state: "exited"}

      is_integer(plan[:restarts_after_ms]) and c.restart_count == 0 and
          ran_ms >= plan.restarts_after_ms ->
        %{
          c
          | restart_count: 1,
            started_at: DateTime.add(started_at, plan.restarts_after_ms, :millisecond)
        }

      is_integer(plan[:restarts_every_ms]) and ran_ms >= plan.restarts_every_ms ->
        settle(%{
          c
          | restart_count: c.restart_count + 1,
            started_at: DateTime.add(started_at, plan.restarts_every_ms, :millisecond)
        })

      true ->
        c
    end
  end

  defp settle(c), do: c

  defp inspect_body(c) do
    state =
      %{
        "Status" => c.state,
        "Running" => c.state == "running",
        "Restarting" => false,
        "ExitCode" => if(c.state == "exited", do: 1, else: 0),
        "StartedAt" =>
          if(c.started_at, do: DateTime.to_iso8601(c.started_at), else: "0001-01-01T00:00:00Z")
      }
      |> put_health(c)

    %{
      "Id" => c.id,
      "Name" => "/" <> c.name,
      "Image" => c.image_id,
      "RestartCount" => c.restart_count,
      "State" => state,
      "HostConfig" => %{"RestartPolicy" => c.restart_policy, "NetworkMode" => c.network_mode},
      "Config" =>
        Map.merge(c.config, %{"Labels" => c.labels, "Image" => c.image, "Tty" => false}),
      "NetworkSettings" => %{
        "Networks" => Map.new(c.networks, &{&1, %{"Aliases" => Map.get(c.aliases, &1, [])}})
      }
    }
  end

  defp put_health(state, %{healthcheck?: false}), do: state

  defp put_health(state, %{state: "running"} = c) do
    statuses = Map.get(c.plan, :health, ["healthy"])
    status = Enum.at(statuses, c.inspects, List.last(statuses))
    Map.put(state, "Health", %{"Status" => status, "Log" => []})
  end

  defp put_health(state, _c), do: Map.put(state, "Health", %{"Status" => "starting", "Log" => []})

  defp run_hook_then_create(daemon, name, body) do
    run_hook(daemon, get_in(body, ["Labels", "homelab.deployment_id"]))
    create(daemon, name, body)
  end

  defp create(daemon, name, body) do
    Agent.get_and_update(daemon, &do_create(&1, name, body))
  end

  defp do_create(s, name, body) do
    cond do
      find(s, name) ->
        {{:error, {:conflict, %{"message" => "name in use"}}}, s}

      donor_missing?(s, get_in(body, ["HostConfig", "NetworkMode"])) ->
        {not_found(), s}

      true ->
        case next_plan(s, get_in(body, ["Labels", "homelab.deployment_id"])) do
          {%{create: {:error, _} = error}, s} -> {error, s}
          {plan, s} -> add_container(s, name, body, plan)
        end
    end
  end

  defp add_container(s, name, body, plan) do
    id = "c#{s.next}"

    container = %{
      id: id,
      seq: s.next,
      name: name,
      state: "created",
      image: body["Image"],
      image_id: Map.get(s.images, body["Image"], body["Image"]),
      labels: body["Labels"] || %{},
      config: Map.take(body, ["Env", "Cmd", "Entrypoint"]),
      aliases:
        for(
          {network, %{"Aliases" => aliases}} <-
            get_in(body, ["NetworkingConfig", "EndpointsConfig"]) || %{},
          into: %{},
          do: {network, aliases}
        ),
      restart_policy: get_in(body, ["HostConfig", "RestartPolicy"]),
      network_mode: get_in(body, ["HostConfig", "NetworkMode"]),
      healthcheck?: Map.has_key?(body, "Healthcheck"),
      plan: plan,
      inspects: 0,
      run: 0,
      joined: nil,
      networks: created_on(get_in(body, ["HostConfig", "NetworkMode"])),
      started_at: nil,
      restart_count: 0
    }

    {{:ok, %{"Id" => id}},
     %{s | containers: Map.put(s.containers, id, container), next: s.next + 1}}
  end

  defp created_on("container:" <> _donor), do: []
  defp created_on("host"), do: []
  defp created_on(nil), do: []
  defp created_on(network), do: [network]

  defp donor_missing?(s, "container:" <> donor), do: find(s, donor) == nil
  defp donor_missing?(_s, _network_mode), do: false

  defp next_plan(s, key) do
    case Map.get(s.plans, key, []) do
      [plan | rest] -> {plan, put_in(s.plans[key], rest)}
      [] -> {%{}, s}
    end
  end

  defp start(daemon, ref) do
    Agent.get_and_update(daemon, &do_start(&1, ref))
  end

  defp do_start(s, ref) do
    case find(s, ref) do
      nil ->
        {not_found(), s}

      %{state: "running"} ->
        {{:ok, :not_modified}, s}

      %{plan: %{start: {:error, _} = error}} ->
        {error, s}

      c ->
        case join(s, c) do
          {:error, _} = error ->
            {error, s}

          {:ok, joined} ->
            s = record_overlap(s, c)

            c = %{
              c
              | state: "running",
                inspects: 0,
                run: c.run + 1,
                joined: joined,
                started_at: DateTime.utc_now(),
                restart_count: 0
            }

            s = put_in(s.containers[c.id], c)
            {{:ok, %{}}, %{s | log: [{:start, c.id} | s.log]}}
        end
    end
  end

  defp join(s, %{network_mode: "container:" <> donor_ref}) do
    case find(s, donor_ref) do
      %{state: "running"} = donor ->
        {:ok, {donor.id, donor.run}}

      %{id: id} ->
        {:error,
         {:http_error, 500,
          %{"message" => "cannot join network of a non running container: #{id}"}}}

      nil ->
        {:error,
         {:http_error, 500,
          %{"message" => "joining network namespace of container: No such container"}}}
    end
  end

  defp join(_s, _c), do: {:ok, nil}

  defp restart(daemon, ref) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil ->
          {not_found(), s}

        c ->
          s = put_in(s.containers[c.id], %{c | state: "exited"})
          do_start(s, c.id)
      end
    end)
  end

  defp record_overlap(s, c) do
    key = c.labels["homelab.deployment_id"]

    running =
      s.containers
      |> Map.values()
      |> Enum.filter(
        &(&1.id != c.id and &1.state == "running" and &1.labels["homelab.deployment_id"] == key)
      )

    if running == [],
      do: s,
      else: %{s | overlap: s.overlap ++ [{c.id, Enum.map(running, & &1.id)}]}
  end

  defp stop(daemon, ref) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil ->
          {not_found(), s}

        %{state: "running"} = c ->
          s = put_in(s.containers[c.id], %{c | state: "exited"})
          {{:ok, %{}}, %{s | log: [{:stop, c.id} | s.log]}}

        _stopped ->
          {{:ok, :not_modified}, s}
      end
    end)
  end

  defp rename(daemon, ref, name) do
    Agent.get_and_update(daemon, fn s ->
      cond do
        find(s, name) -> {{:error, {:conflict, %{"message" => "name in use"}}}, s}
        c = find(s, ref) -> {{:ok, %{}}, put_in(s.containers[c.id], %{c | name: name})}
        true -> {not_found(), s}
      end
    end)
  end

  defp update(daemon, ref, %{"RestartPolicy" => policy}) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil -> {not_found(), s}
        c -> {{:ok, %{}}, put_in(s.containers[c.id], %{c | restart_policy: policy})}
      end
    end)
  end

  defp delete(daemon, ref) do
    Agent.get_and_update(daemon, fn s ->
      case {find(s, ref), Map.get(s, :failing_removes, %{})} do
        {nil, _} ->
          {not_found(), s}

        {_c, %{^ref => error}} ->
          {error, s}

        {c, _} ->
          {{:ok, %{}},
           %{s | containers: Map.delete(s.containers, c.id), log: [{:remove, c.id} | s.log]}}
      end
    end)
  end
end
