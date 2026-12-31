defmodule Homelab.Deployments.CrossSpaceNames do
  @moduledoc """
  Finds the apps on the shared network that name an app of another space in their settings.

  On the network HIAB shared with every app before route networks, a container's name
  resolved for all of them. An app that is moved onto a network of its own
  (`Homelab.Deployments.RouteMove`) is reached by name from its own space only, so an app
  that has to reach the other one to start does not start again once either has moved.

  What an app names is read from its environment, its command and its entrypoint, as they
  are stored and as its container runs with them: the stored ones may have been edited and
  not deployed yet. Another app is named when one of its names is there as a whole host
  name. Those are the name of its container or service, and the names Docker gives it on the
  shared network, which include its network aliases there. An alias it has on its space's
  network alone does not resolve in another space and does not count, and neither does a
  name that an app of the same space answers to.

  An environment that cannot be decrypted names nothing here. A release of such an app
  fails before it stops anything.
  """

  import Ecto.Query

  alias Homelab.Deployments.{Access, Deployment, Environment, Netns, SpecBuilder}
  alias Homelab.Docker.Network
  alias Homelab.Repo

  @typedoc "Another app, and the name it is known by."
  @type link :: {Deployment.t(), String.t()}

  @typedoc "The apps a deployment names, and those that name it."
  @type links :: %{names: [link()], named_by: [link()]}

  # A run of the characters a container's name can have. One after a single slash is part of
  # a path, and one before an @ is a user or a mailbox.
  @host ~r"(?<![\w.-])(?<!(?<!/)/)[\w.-]++(?!@)"
  @credentials ~r"//[^/\s@]*@"

  @doc """
  The links between the `deployments` that are on `network`, by deployment id, for those
  that have any. An app that names one that has left the network is among them; one that is
  named only by an app that has left is not.

  Takes deployments as `Deployments.list_route_carriers/0` preloads them.
  """
  @spec links([Deployment.t()], String.t()) ::
          {:ok, %{term() => links()}} | {:error, term()}
  def links([], _network), do: {:ok, %{}}

  def links(deployments, network) do
    with {:ok, workloads} <- Network.describe_on(network, Enum.map(deployments, & &1.external_id)) do
      apps = apps(network)

      found =
        for deployment <- deployments,
            stored = stored_texts(deployment),
            running = get_in(workloads, [deployment.external_id, :runs_with]) || [],
            {other, name} <- named(deployment, stored ++ running, apps, workloads),
            do: {deployment, other, name, name in hosts(stored)}

      {:ok, by_deployment(found)}
    end
  end

  # An app whose stored settings no longer name the other one can be moved, and the other
  # one cannot until it has: the container that runs still names it.
  defp by_deployment(found) do
    Enum.reduce(found, %{}, fn {deployment, other, name, stored?}, links ->
      links = if stored?, do: add(links, deployment.id, :names, {other, name}), else: links
      add(links, other.id, :named_by, {deployment, name})
    end)
  end

  defp add(links, id, side, link) do
    links
    |> Map.put_new(id, %{names: [], named_by: []})
    |> update_in([id, side], &(&1 ++ [link]))
  end

  defp named(deployment, texts, apps, workloads) do
    hosts = hosts(texts)
    {own, others} = Enum.split_with(apps, &(&1.deployment.tenant_id == deployment.tenant_id))
    ours = MapSet.new(Enum.flat_map(own, &(&1.names ++ &1.aliases)))

    for %{deployment: other, names: names} <- others,
        answers_to = names ++ (get_in(workloads, [other.external_id, :names]) || []),
        name = Enum.find(answers_to, &(&1 in hosts and &1 not in ours)),
        do: {other, name}
  end

  # A container behind a VPN container has no name of its own on any network.
  defp apps(network) do
    for deployment <-
          Repo.all(from d in Deployment, order_by: d.id, preload: [:tenant, :app_template]),
        not Netns.child?(deployment) do
      name = String.downcase(SpecBuilder.service_name(deployment.tenant, deployment.app_template))
      aliases = Enum.map(Access.effective_network_aliases(deployment), &String.downcase/1)
      %{deployment: deployment, names: [name, "#{name}.#{network}"], aliases: aliases}
    end
  end

  defp stored_texts(deployment),
    do: Enum.flat_map([deployment | Netns.children(deployment)], &texts_of/1)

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
  def hosts(texts) do
    for text <- texts,
        [host] <- Regex.scan(@host, Regex.replace(@credentials, text, "//")),
        into: MapSet.new(),
        do: host |> String.trim_trailing(".") |> String.downcase()
  end
end
