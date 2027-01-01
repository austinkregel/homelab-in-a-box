defmodule Homelab.Deployments.RouteRange do
  @moduledoc """
  The addresses of the apps' route networks (`Homelab.Deployments.RouteNetwork`).

  Left to itself Docker gives each network a large block of its own pools, and after about
  15 of them takes 192.168.0.0/16, where home networks are. A bridge puts a route for its
  block on the host, and everything else in that block is then out of the host's reach. So
  HIAB has a range for these networks, `get/0`, which an operator can change, and takes one
  block of 64 addresses out of it for each.

  This is for bridges. An overlay network puts no route on the host, and on a Swarm manager
  Docker chooses its addresses.

  ## What is free

  A block that overlaps the subnet of no Docker network and no route of the host
  (`Homelab.Docker.HostRoutes`). Docker itself refuses the first and says nothing about the
  second. When there is no such block, or the routes cannot be read, no network is made, and
  the error says what is in the way and what to change: an address of Docker's choice would
  be the fault this is there to avoid.

  One network is made at a time, so no two get the same block. The host's routes are kept
  for five minutes, because reading them takes a container of its own and many apps can be
  moved one after the other. They are read again before anything fails.

  ## Changing it

  A network keeps its addresses for as long as it is there. `renew/1` replaces one that has
  addresses outside the range, when no app's container is on it: once the app was stopped.
  """

  alias Homelab.Deployments.RouteNetwork
  alias Homelab.Docker.{Client, HostRoutes, Network}
  alias Homelab.Networking.Cidr
  alias Homelab.Settings

  @setting "route_network_range"
  @default "10.201.0.0/16"

  # 61 containers beside the gateway: Traefik and the one app. 1,024 networks in a /16.
  @block_length 26
  @smallest_range 24
  @private ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]

  @routes_kept_for_ms 5 * 60 * 1000

  @doc_url "https://github.com/austinkregel/homelab-in-a-box/blob/main/docs/" <>
             "networking.md#addresses-of-app-networks"
  @where "Settings → Infrastructure → App network addresses"

  @doc "The setting that holds the range."
  @spec setting() :: String.t()
  def setting, do: @setting

  @doc "The range in use."
  @spec get() :: String.t()
  def get, do: Settings.get(@setting, @default)

  @doc "The page that says how the range is used and changed."
  @spec doc_url() :: String.t()
  def doc_url, do: @doc_url

  # -- choosing another --

  @doc """
  Saves `text` as the range for the networks made from now on. `{:error, message}` when it
  is no range to use, or overlaps a network or a route this host has for something else.
  """
  @spec put(String.t()) :: :ok | {:error, String.t()}
  def put(text) do
    with {:ok, range} <- validate(text),
         :ok <- clear_of_others(range),
         do: save(Cidr.to_string(range))
  end

  defp save(range) do
    case Settings.set(@setting, range, category: "infrastructure") do
      {:ok, _setting} -> :ok
      {:error, changeset} -> {:error, Settings.describe_refusal(changeset)}
    end
  end

  @doc "The range `text` names, or why it cannot be one. Asks nothing of the host."
  @spec validate(String.t()) :: {:ok, Cidr.block()} | {:error, String.t()}
  def validate(text) do
    text = String.trim(text)

    case text =~ "/" && Cidr.parse(text) do
      {:ok, range} -> validate_block(range, text)
      _ -> {:error, "#{text} is no range of IPv4 addresses. Write it like #{@default}."}
    end
  end

  defp validate_block({_address, length} = range, text) do
    cond do
      not Cidr.aligned?(range) ->
        {:error,
         "#{text} does not start where a /#{length} can. The one it is in is " <>
           "#{range |> Cidr.normalize() |> Cidr.to_string()}."}

      length > @smallest_range ->
        {:error, "#{text} is too small. Use a /#{@smallest_range} or larger."}

      not Enum.any?(@private, &Cidr.covers?(parse!(&1), range)) ->
        {:error,
         "#{text} is not for private networks. Choose a range inside #{Enum.join(@private, ", ")}."}

      true ->
        {:ok, range}
    end
  end

  defp clear_of_others(range) do
    with {:ok, networks} <- networks(), {:ok, routes} <- read_routes() do
      case in_the_way(range, networks, routes) do
        [] ->
          :ok

        others ->
          {:error,
           "#{Cidr.to_string(range)} overlaps what this host already has: " <>
             "#{describe_all(others)}. Choose another range."}
      end
    else
      {:error, reason} -> {:error, "The range was not saved. " <> unreadable(reason)}
    end
  end

  # -- making a network --

  @doc """
  Makes the route network `name`, a bridge, with the first free block of the range. `:ok`
  too when it is there by now. `{:error, {:no_route_addresses, message}}` when there is no
  free block or that cannot be told, with what to do about it.
  """
  @spec create(String.t()) :: :ok | {:error, term()}
  def create(name) do
    alone(fn ->
      case inspect_network(name) do
        :not_found -> with {:ok, block} <- free_block(), do: create(name, block)
        {:ok, _network} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp create(name, {first, _length} = block) do
    config = %{"Subnet" => Cidr.to_string(block), "Gateway" => Cidr.format_address(first + 1)}
    body = %{"Name" => name, "Driver" => "bridge", "IPAM" => %{"Config" => [config]}}

    case Client.post("/networks/create", body) do
      {:ok, _created} ->
        :ok

      {:error, {:http_error, _status, %{"message" => message}} = reason}
      when is_binary(message) ->
        if message =~ "overlaps", do: after_overlap(name, block, reason), else: failed(reason)

      {:error, reason} ->
        failed(reason)
    end
  end

  # A network that came after the list was read has the block, and the next list has it. When
  # that leaves the same block free, Docker sees something that HIAB does not, and asking
  # again changes nothing.
  defp after_overlap(name, refused, reason) do
    forget_routes()

    case free_block() do
      {:ok, ^refused} -> failed(reason)
      {:ok, block} -> create(name, block)
      {:error, reason} -> {:error, reason}
    end
  end

  defp failed(reason), do: {:error, {:network_create_failed, reason}}

  @doc """
  Gives a route network with addresses outside the range others in it, by making it again.
  Nothing is done for one that any container besides Traefik's is on, running or stopped, or
  for an overlay. The release that follows puts Traefik and the app on it.
  """
  @spec renew(String.t()) :: :ok | {:error, term()}
  def renew(name) do
    alone(fn ->
      with {:ok, %{"Driver" => "bridge"} = network} <- inspect_network(name),
           true <- outside?(network),
           {:ok, []} <- apps_on(name),
           {:ok, block} <- free_block(),
           :ok <- RouteNetwork.remove(name) do
        create(name, block)
      else
        {:error, reason} -> {:error, reason}
        _nothing_to_do -> :ok
      end
    end)
  end

  defp outside?(network) do
    range = range()
    blocks = blocks_of(network)
    blocks != [] and not Enum.all?(blocks, &Cidr.covers?(range, &1))
  end

  defp apps_on(name) do
    with {:ok, names} <- Network.containers(name),
         do: {:ok, names -- [Homelab.Infrastructure.traefik_container()]}
  end

  # -- what is free --

  defp free_block do
    with {:error, _reason} <- free_block(kept_routes()) do
      free_block(read_routes())
    end
  end

  defp free_block({:error, reason}), do: {:error, {:no_route_addresses, unreadable(reason)}}

  defp free_block({:ok, routes}) do
    range = range()

    case networks() do
      {:ok, networks} ->
        taken = Enum.map(networks, & &1.block) ++ Enum.map(routes, & &1.block)

        case Cidr.first_free(range, @block_length, taken) do
          {:ok, block} -> {:ok, block}
          :none -> {:error, {:no_route_addresses, none_free(range, networks, routes)}}
        end

      {:error, reason} ->
        {:error, {:no_route_addresses, unreadable(reason)}}
    end
  end

  defp range, do: parse!(get())

  defp parse!(text) do
    {:ok, block} = Cidr.parse(text)
    block
  end

  # The subnets of every network Docker has, HIAB's and others.
  defp networks do
    case Client.get("/networks") do
      {:ok, networks} when is_list(networks) ->
        {:ok, for(network <- networks, block <- blocks_of(network), do: named(network, block))}

      {:ok, other} ->
        {:error, {:unexpected_networks_body, other}}

      {:error, reason} ->
        {:error, {:networks_unlisted, reason}}
    end
  end

  defp named(%{"Name" => name}, block), do: %{name: name, block: block}

  defp blocks_of(network) do
    for %{"Subnet" => subnet} <- List.wrap(get_in(network, ["IPAM", "Config"])),
        {:ok, block} <- [Cidr.parse(subnet)],
        do: Cidr.normalize(block)
  end

  defp inspect_network(name) do
    case Client.get("/networks/#{name}") do
      {:ok, network} -> {:ok, network}
      {:error, {:not_found, _body}} -> :not_found
      {:error, reason} -> {:error, reason}
    end
  end

  # -- the host's routes --

  defp kept_routes do
    case :persistent_term.get({__MODULE__, :routes}, nil) do
      {read_at, routes} ->
        if now() - read_at < kept_for_ms(), do: {:ok, routes}, else: read_routes()

      nil ->
        read_routes()
    end
  end

  defp read_routes do
    with {:ok, routes} <- reader().read() do
      :persistent_term.put({__MODULE__, :routes}, {now(), routes})
      {:ok, routes}
    end
  end

  @doc "Has the host's routes read again the next time they are needed."
  @spec forget_routes() :: :ok
  def forget_routes do
    :persistent_term.erase({__MODULE__, :routes})
    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp kept_for_ms, do: Application.get_env(:homelab, :host_routes_ms, @routes_kept_for_ms)
  defp reader, do: Application.get_env(:homelab, :host_routes, HostRoutes)

  # -- what is in the way --

  # Everything but the route networks that overlaps the range. A Docker network has a route
  # on the host too, which says nothing its network does not.
  defp in_the_way(range, networks, routes) do
    others = Enum.reject(networks, &RouteNetwork.route_network?(&1.name))
    of_docker = Enum.map(networks, & &1.block)

    for(network <- others, Cidr.overlap?(network.block, range), do: {:network, network}) ++
      for route <- routes,
          Cidr.overlap?(route.block, range),
          not Enum.any?(of_docker, &Cidr.covers?(&1, route.block)),
          do: {:route, route}
  end

  defp none_free(range, networks, routes) do
    others = in_the_way(range, networks, routes)
    covering = Enum.find(others, fn {_kind, other} -> Cidr.covers?(other.block, range) end)
    name = Cidr.to_string(range)

    why =
      cond do
        covering ->
          "#{covering |> describe() |> String.replace_prefix("the", "The")} covers all of #{name}, the range HIAB has for app networks."

        others != [] ->
          "No addresses are left in #{name}, the range HIAB has for app networks. Besides " <>
            "app networks these are in it: #{describe_all(others)}."

        true ->
          "No addresses are left in #{name}, the range HIAB has for app networks."
      end

    why <> " Choose another range under #{@where}. How: #{@doc_url}"
  end

  defp unreadable(reason) do
    "HIAB cannot tell which addresses are free for app networks, because it could not read " <>
      "this host's routes and networks: #{inspect(reason)}. How it chooses them: #{@doc_url}"
  end

  defp describe_all(others), do: Enum.map_join(others, ", ", &describe/1)

  defp describe({:network, %{name: name, block: block}}),
    do: "the Docker network #{name} (#{Cidr.to_string(block)})"

  defp describe({:route, %{text: text}}), do: "the route \"#{text}\""

  defp alone(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])
end
