defmodule Homelab.Deployments.CrossSpaceNames do
  @moduledoc """
  Finds the apps that name something in their settings which a network of their own cuts
  them off from: an app of another space, HIAB itself, or another container of HIAB's, such
  as its databases.

  On the network HIAB shared with every app before route networks, a container's name
  resolved for all of them. An app that is moved onto a network of its own
  (`Homelab.Deployments.RouteMove`) is reached by name from its own space only, so an app
  that has to reach the other one to start does not start again once either has moved.

  ## What counts

  What an app names is read from its environment, its command and its entrypoint, as they
  are stored and as its container has them: the stored ones may have been edited and not
  deployed yet. It counts whatever state the app is in, and whether or not its container is
  on the shared network: running, stopped, failed, unhealthy, or without a container. Only
  an app that runs, on a network of its own, has shown that it does without the name, and
  no longer counts.

  Another app is named when one of its names is there as a whole host name. Those are the
  name of its container or service, and the names Docker gives it on the shared network,
  which include its network aliases there. An alias it has on its space's network alone does
  not resolve in another space and does not count, and neither does a name that an app of
  the same space answers to. A name that HIAB would give an app of another space, and that
  no app has, is one of an app that was deleted.

  A container on the shared network that no app of HIAB's made is HIAB itself, another
  container of HIAB's, such as its databases, or one the operator put there. Traefik does
  not count: every route network has it. One that is on the network of the app's space as
  well stays reachable there. HIAB's own names and the aliases of the others are ordinary
  words, so they count only with an address around them: after `//`, or before a port. The
  same goes for the name of an app that was deleted, which can also be that of a database:
  `homelab_media_web`.

  An environment that cannot be decrypted names nothing here. A release of such an app
  fails before it stops anything.

  ## Other networks

  A release builds an app's container for the networks HIAB gives it, so one that is on
  another network as well loses that. Someone attached it by hand, or it is the network of
  its space from before the space's slug was changed, which other apps of the space may
  still be on. Those networks are in `networks`.
  """

  import Ecto.Query

  alias Homelab.Deployments.{Access, Deployment, Environment, Netns, RouteNetwork, SpecBuilder}
  alias Homelab.Docker.Network
  alias Homelab.Infrastructure
  alias Homelab.Repo
  alias Homelab.SelfContainer
  alias Homelab.Tenants.Tenant

  @typedoc """
  Another app and the name in question. `works?` is whether the name resolves now and
  leads to it: both are on the shared network, and running. `by` is the app whose settings
  have the name, which may be one that runs behind the app the link is of.
  """
  @type link :: %{app: Deployment.t(), name: String.t(), works?: boolean(), by: Deployment.t()}

  @typedoc """
  Something named that is no app: HIAB itself, a container that no app of HIAB's made, or
  an app that is not there any more, with the name of the space it was in.
  """
  @type other :: %{
          what: :hiab | :no_app | {:deleted_from, String.t()},
          name: String.t(),
          works?: boolean(),
          by: Deployment.t()
        }

  @typedoc """
  What the deployment `of` names, the apps that name it, and the networks its container is
  on that a release would not give it.
  """
  @type links :: %{
          of: Deployment.t(),
          names: [link()],
          named_by: [link()],
          others: [other()],
          networks: [String.t()]
        }

  # A run of the characters a container's name can have. One after a single slash is part of
  # a path unless a port follows it, and one before an @ is a user or a mailbox.
  @host ~r"(?<![\w.-])(?:(?<!(?<!/)/)[\w.-]++(?!@)|[\w.-]++(?=:\d))"
  @address ~r"(?<=//)[\w.-]++(?!@)|(?<![\w.-])[\w.-]++(?=:\d)"
  @credentials ~r"//[^/\s@]*@"

  @doc """
  What is linked to what, by deployment id, for the deployments that are linked to
  anything. `network` is the one the apps shared.

  `always` are the ids of deployments whose settings count even while they run on a network
  of their own.
  """
  @spec links(String.t(), [term()]) :: {:ok, %{term() => links()}} | {:error, term()}
  def links(network, always \\ []) do
    with {:ok, workloads} <- Network.survey(network),
         by_id = Map.new(workloads, &{&1.id, &1}),
         apps = apps(network, by_id),
         naming = Enum.filter(apps, &(&1.deployment.id in always or counts?(&1))),
         no_apps = Enum.filter(workloads, &no_app?/1),
         {:ok, described} <-
           Network.describe(network, to_describe(naming, apps, by_id) ++ no_apps) do
      seen = %{
        apps: Enum.map(apps, &answers_to(&1, described)),
        no_apps: for(%{id: id} <- no_apps, workload = described[id], do: names_of(workload)),
        spaces: Repo.all(from t in Tenant, order_by: t.id)
      }

      {:ok,
       naming
       |> Enum.flat_map(&(other_networks(&1, network) ++ found(&1, seen, described)))
       |> by_deployment()}
    end
  end

  defp other_networks(%{workload: nil}, _shared), do: []

  defp other_networks(%{deployment: deployment, workload: %{networks: networks}}, shared) do
    given = [
      shared,
      SpecBuilder.tenant_network(deployment.tenant),
      RouteNetwork.name(deployment),
      # What Docker calls the network of an app on Host network.
      "host"
    ]

    for network <- Enum.sort(networks -- given), do: {deployment, {:network, network}}
  end

  # A container behind a VPN container has no name of its own on any network, and what it
  # names it names from there. One on the host's network resolves no container's name.
  defp apps(network, by_id) do
    for deployment <-
          Repo.all(
            from d in Deployment,
              order_by: d.id,
              preload: [:tenant, :app_template, network_children: [:tenant, :app_template]]
          ),
        not Netns.child?(deployment),
        on_shared?(by_id[deployment.external_id]) or not Access.host_network_mode?(deployment) do
      name = String.downcase(SpecBuilder.service_name(deployment.tenant, deployment.app_template))

      %{
        deployment: deployment,
        workload: by_id[deployment.external_id],
        names: [name, "#{name}.#{network}"],
        aliases: Enum.map(Access.effective_network_aliases(deployment), &String.downcase/1)
      }
    end
  end

  defp on_shared?(nil), do: false
  defp on_shared?(%{on?: on?}), do: on?

  defp counts?(%{deployment: deployment, workload: workload}) do
    members = [deployment | Netns.children(deployment)]
    not (Enum.all?(members, &(&1.status == :running)) and apart?(deployment, workload))
  end

  defp apart?(_deployment, nil), do: false
  defp apart?(_deployment, %{on?: true}), do: false
  defp apart?(_deployment, %{running?: false}), do: false

  defp apart?(deployment, %{labels: labels}) do
    not SpecBuilder.carries_route?(deployment) or
      RouteNetwork.of_labels(labels) == RouteNetwork.name(deployment)
  end

  # Every container whose settings or whose names on the shared network are needed.
  defp to_describe(naming, apps, by_id) do
    members =
      for %{deployment: deployment} <- naming,
          member <- [deployment | Netns.children(deployment)],
          do: by_id[member.external_id]

    (members ++ for(%{workload: %{on?: true} = workload} <- apps, do: workload))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.id)
  end

  # The task containers of a Swarm service belong to it.
  defp no_app?(%{kind: :container, on?: true, labels: labels, names: names}) do
    not is_map_key(labels, "homelab.deployment_id") and
      not is_map_key(labels, "homelab.managed") and
      not is_map_key(labels, "com.docker.swarm.service.id") and
      Infrastructure.traefik_container() not in names
  end

  defp no_app?(_workload), do: false

  defp answers_to(%{workload: %{on?: true, id: id}} = app, described),
    do: %{app | names: Enum.uniq(app.names ++ (get_in(described, [id, :names]) || []))}

  defp answers_to(app, _described), do: app

  defp names_of(%{id: id, names: [name | aliases]} = workload) do
    itself = SelfContainer.id()

    if itself != nil and String.starts_with?(id, itself),
      do: %{what: :hiab, whole: [], addressed: workload.names, workload: workload},
      else: %{what: :no_app, whole: [name], addressed: aliases, workload: workload}
  end

  defp found(%{deployment: deployment} = app, seen, described) do
    {own, others} = Enum.split_with(seen.apps, &(&1.deployment.tenant_id == deployment.tenant_id))
    ours = MapSet.new(Enum.flat_map(own, &(&1.names ++ &1.aliases)))

    for member <- [deployment | Netns.children(deployment)],
        stored = texts_of(member),
        running = get_in(described, [member.external_id, :runs_with]) || [],
        found <-
          apps_named(app, others, hosts(stored), hosts(running), ours) ++
            no_apps_named(app, seen.no_apps, stored, ours) ++ gone(app, seen, addresses(stored)),
        do: {deployment, Map.put(found, :by, member)}
  end

  # An app whose stored settings no longer name the other one can be moved, and the other
  # one cannot until it has: its container still names it.
  defp apps_named(app, others, stored, running, ours) do
    for named <- others,
        names = Enum.reject(named.names, &(&1 in ours)),
        {name, stored?} <- called(names, stored, running),
        do: %{
          app: named.deployment,
          name: name,
          works?: works?(app) and works?(named),
          stored?: stored?
        }
  end

  defp called(names, stored, running) do
    in_stored = Enum.find(names, &(&1 in stored))
    name = in_stored || Enum.find(names, &(&1 in running))
    if name, do: [{name, in_stored != nil}], else: []
  end

  defp works?(%{deployment: %{status: status}, workload: workload}),
    do: status == :running and on_shared?(workload)

  # Only by the stored settings: what the app's container names is lost to that app alone.
  defp no_apps_named(%{deployment: deployment} = app, no_apps, stored, ours) do
    space = SpecBuilder.tenant_network(deployment.tenant)
    {whole, addressed} = {hosts(stored), addresses(stored)}

    for container <- no_apps,
        space not in container.workload.networks,
        name =
          Enum.find(container.whole, &(&1 in whole and &1 not in ours)) ||
            Enum.find(container.addressed, &(&1 in addressed and &1 not in ours)),
        do: %{
          what: container.what,
          name: name,
          works?: works?(app) and container.workload.running?
        }
  end

  defp gone(%{deployment: deployment}, seen, hosts) do
    known = MapSet.new(Enum.flat_map(seen.apps, & &1.names))

    for space <- seen.spaces,
        space.id != deployment.tenant_id,
        host <- hosts,
        String.starts_with?(host, names_start(space)),
        host not in known,
        do: %{what: {:deleted_from, space.name}, name: host, works?: false}
  end

  defp names_start(space), do: String.downcase(SpecBuilder.service_name(space, %{slug: ""}))

  defp by_deployment(found) do
    Enum.reduce(found, %{}, fn
      {deployment, %{app: other, stored?: stored?} = link}, links ->
        link = Map.delete(link, :stored?)
        links = if stored?, do: add(links, deployment, :names, link), else: links
        add(links, other, :named_by, %{link | app: link.by})

      {deployment, {:network, network}}, links ->
        add(links, deployment, :networks, network)

      {deployment, other}, links ->
        add(links, deployment, :others, other)
    end)
  end

  defp add(links, deployment, side, link) do
    links
    |> Map.put_new(deployment.id, %{
      of: deployment,
      names: [],
      named_by: [],
      others: [],
      networks: []
    })
    |> update_in([deployment.id, side], &(&1 ++ [link]))
  end

  defp texts_of(deployment) do
    env =
      case Environment.effective(deployment) do
        {:ok, env} -> Map.values(env)
        {:error, {:undecryptable_env, _keys}} -> []
      end

    Enum.map(
      env ++
        List.wrap(Access.effective_command(deployment)) ++
        List.wrap(Access.effective_entrypoint(deployment)),
      &to_string/1
    )
  end

  @doc "Every host name that could be in `texts`, in lower case."
  @spec hosts([String.t()]) :: MapSet.t(String.t())
  def hosts(texts), do: scan(@host, texts)

  @doc "Those of `hosts/1` that have an address around them: after `//`, or before a port."
  @spec addresses([String.t()]) :: MapSet.t(String.t())
  def addresses(texts), do: scan(@address, texts)

  # A text is read as it is and with what JSON and URLs escape undone: `http:\/\/web`,
  # `http%3A%2F%2Fweb`, and a line break written as `\n` right before a name.
  defp scan(regex, texts) do
    for text <- texts,
        text <- Enum.uniq([text, unescaped(text)]),
        [host] <- Regex.scan(regex, Regex.replace(@credentials, text, "//")),
        into: MapSet.new(),
        do: host |> String.trim_trailing(".") |> String.downcase()
  end

  defp unescaped(text) do
    text = text |> String.replace("\\/", "/") |> String.replace(["\\n", "\\r", "\\t"], " ")
    Regex.replace(~r/%([0-9A-Fa-f]{2})/, text, fn _, hex -> <<String.to_integer(hex, 16)>> end)
  end
end
