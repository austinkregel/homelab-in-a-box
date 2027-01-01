defmodule Homelab.Deployments.NetworkRange do
  @moduledoc """
  The addresses of the networks HIAB makes: those of spaces, and the apps' route networks
  (`Homelab.Deployments.RouteNetwork`).

  Left to itself Docker gives each network a large block of its own pools, and after about
  15 of them takes 192.168.0.0/16, where home networks are. A bridge puts a route for its
  block on the host, and everything else in that block is then out of the host's reach. So
  HIAB has a range for these networks, `get/0`, which an operator can change.

  ## Two halves

  Route networks get their blocks from the lower half of the range, 64 addresses each, and
  spaces from the upper half, 256 each, because a space holds all its apps and databases.

  An app that has to be told which proxies to trust is told the lower half (`halves/1`).
  Nothing but Traefik shares a route network with an app. Were spaces in the same half, any
  container in the app's space could pass itself off as Traefik.

  ## Bridges only

  An overlay network puts no route on the host, and on a Swarm manager Docker chooses its
  addresses. HIAB's own networks are Docker's choice too (`kind/1`).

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

  A network keeps its addresses for as long as it is there, and that of a space is never
  made again for them. `renew/1` replaces a route network that has addresses outside its
  half, when no app's container is on it: once the app was stopped.
  """

  alias Homelab.Deployments.{RouteNetwork, SpecBuilder}
  alias Homelab.Docker.{Client, HostRoutes, Network}
  alias Homelab.Networking.Cidr
  alias Homelab.Settings

  @setting "network_range"
  @default "10.201.0.0/16"

  # Beside the gateway: Traefik and one app, or everything in a space.
  @block_length %{apps: 26, spaces: 24}

  # 32 apps and 8 spaces.
  @smallest_range 20
  @private ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]

  @routes_kept_for_ms 5 * 60 * 1000

  @doc_url "https://github.com/austinkregel/homelab-in-a-box/blob/main/docs/" <>
             "networking.md#network-addresses"
  @where "Settings → Infrastructure → Network addresses"

  @typedoc "What a network of the range is for, which says the half its block is in."
  @type kind :: :apps | :spaces

  @doc "The setting that holds the range."
  @spec setting() :: String.t()
  def setting, do: @setting

  @doc "The range in use."
  @spec get() :: String.t()
  def get, do: Settings.get(@setting, @default)

  @doc "The page that says how the range is used and changed."
  @spec doc_url() :: String.t()
  def doc_url, do: @doc_url

  @doc "Which networks named `name` are, or nil for one that gets no addresses from here."
  @spec kind(String.t()) :: kind() | nil
  def kind(name) do
    cond do
      RouteNetwork.route_network?(name) -> :apps
      SpecBuilder.tenant_network?(name) -> :spaces
      true -> nil
    end
  end

  @doc """
  The half of the range `text` for each kind of network, and how many it has room for.
  `{:error, message}` when `text` is no range to use (`validate/1`).
  """
  @spec halves(String.t()) ::
          {:ok, %{kind() => %{range: String.t(), room: pos_integer()}}} | {:error, String.t()}
  def halves(text) do
    with {:ok, range} <- validate(text) do
      {:ok,
       Map.new(@block_length, fn {kind, length} ->
         {_first, half_length} = half = half(range, kind)
         {kind, %{range: Cidr.to_string(half), room: Integer.pow(2, length - half_length)}}
       end)}
    end
  end

  defp half(range, :apps), do: range |> Cidr.halves() |> elem(0)
  defp half(range, :spaces), do: range |> Cidr.halves() |> elem(1)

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
      _ -> {:error, "\"#{text}\" is no range of IPv4 addresses. Write it like #{@default}."}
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
      case in_the_way(range, range, networks, routes) do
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
  Makes the bridge `name`, a network of `kind`, with the first free block of its half.
  `:ok` too when it is there by now. `{:error, message}`, a text with what to do about it,
  when there is no free block or that cannot be told.
  """
  @spec create(String.t(), kind()) :: :ok | {:error, String.t() | term()}
  def create(name, kind) do
    alone(fn ->
      case inspect_network(name) do
        :not_found -> create_in_free_block(name, kind)
        {:ok, _network} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp create_in_free_block(name, kind) do
    with {:ok, block} <- free_block(kind), do: create_with(name, kind, block)
  end

  defp create_with(name, kind, {first, _length} = block) do
    config = %{"Subnet" => Cidr.to_string(block), "Gateway" => Cidr.format_address(first + 1)}
    body = %{"Name" => name, "Driver" => "bridge", "IPAM" => %{"Config" => [config]}}

    case Client.post("/networks/create", body) do
      {:ok, _created} ->
        :ok

      {:error, {:http_error, _status, %{"message" => message}} = reason}
      when is_binary(message) ->
        if message =~ "overlaps",
          do: after_overlap(name, kind, block, reason),
          else: failed(reason)

      {:error, reason} ->
        failed(reason)
    end
  end

  # A network that came after the list was read has the block, and the next list has it. When
  # that leaves the same block free, Docker sees something that HIAB does not, and asking
  # again changes nothing.
  defp after_overlap(name, kind, refused, reason) do
    forget_routes()

    case free_block(kind) do
      {:ok, ^refused} -> failed(reason)
      {:ok, block} -> create_with(name, kind, block)
      {:error, reason} -> {:error, reason}
    end
  end

  defp failed(reason), do: {:error, {:network_create_failed, reason}}

  @doc """
  Gives a route network with addresses outside its half others in it, by making it again.
  Nothing is done for one that any container besides Traefik's is on, running or stopped, or
  for an overlay. The release that follows puts Traefik and the app on it.
  """
  @spec renew(String.t()) :: :ok | {:error, term()}
  def renew(name) do
    alone(fn ->
      with {:ok, %{"Driver" => "bridge"} = network} <- inspect_network(name),
           true <- outside?(network),
           {:ok, []} <- apps_on(name),
           {:ok, block} <- free_block(:apps),
           :ok <- RouteNetwork.remove(name) do
        create_with(name, :apps, block)
      else
        {:error, reason} -> {:error, reason}
        _nothing_to_do -> :ok
      end
    end)
  end

  defp outside?(network) do
    half = half(range(), :apps)
    blocks = blocks_of(network)
    blocks != [] and not Enum.all?(blocks, &Cidr.covers?(half, &1))
  end

  defp apps_on(name) do
    with {:ok, names} <- Network.containers(name),
         do: {:ok, names -- [Homelab.Infrastructure.traefik_container()]}
  end

  # -- what is free --

  defp free_block(kind) do
    with {:error, _message} <- free_block(kind, kept_routes()) do
      free_block(kind, read_routes())
    end
  end

  defp free_block(_kind, {:error, reason}), do: {:error, unreadable(reason)}

  defp free_block(kind, {:ok, routes}) do
    half = half(range(), kind)

    case networks() do
      {:ok, networks} ->
        taken = Enum.map(networks, & &1.block) ++ Enum.map(routes, & &1.block)

        case Cidr.first_free(half, @block_length[kind], taken) do
          {:ok, block} -> {:ok, block}
          :none -> {:error, none_free(kind, half, networks, routes)}
        end

      {:error, reason} ->
        {:error, unreadable(reason)}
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

  # Everything that overlaps `part` of the range and is not HIAB's own there. A Docker
  # network has a route on the host too, which says nothing its network does not.
  defp in_the_way(part, range, networks, routes) do
    of_docker = Enum.map(networks, & &1.block)

    for(
      network <- networks,
      Cidr.overlap?(network.block, part),
      not belongs?(network, range),
      do: {:network, network}
    ) ++
      for route <- routes,
          Cidr.overlap?(route.block, part),
          not Enum.any?(of_docker, &Cidr.covers?(&1, route.block)),
          do: {:route, route}
  end

  # A route network can get others by `renew/1` wherever it is, and no container but
  # Traefik's and the app's is on it. The network of a space cannot, and in the lower half
  # it has the addresses that apps are told to trust.
  defp belongs?(%{name: name, block: block}, range) do
    case kind(name) do
      :apps -> true
      :spaces -> Cidr.covers?(half(range, :spaces), block)
      nil -> false
    end
  end

  defp none_free(kind, half, networks, routes) do
    others = in_the_way(half, range(), networks, routes)
    covering = Enum.find(others, fn {_kind, other} -> Cidr.covers?(other.block, half) end)

    why =
      cond do
        covering ->
          "#{covering |> describe() |> String.replace_prefix("the", "The")} covers all of " <>
            "#{part(kind, half)}."

        others != [] ->
          "No addresses are left in #{part(kind, half)}. These are in it too: " <>
            "#{describe_all(others)}."

        true ->
          "No addresses are left in #{part(kind, half)}."
      end

    why <> " Choose another range under #{@where}. How: #{@doc_url}"
  end

  defp part(:apps, half), do: "#{Cidr.to_string(half)}, the half of HIAB's range for apps"
  defp part(:spaces, half), do: "#{Cidr.to_string(half)}, the half of HIAB's range for spaces"

  defp unreadable(reason) do
    "HIAB cannot tell which addresses are free for a new network, because it could not read " <>
      "this host's routes and networks: #{inspect(reason)}. How it chooses them: #{@doc_url}"
  end

  defp describe_all(others), do: Enum.map_join(others, ", ", &describe/1)

  defp describe({:network, %{name: name, block: block}}),
    do: "the Docker network #{name} (#{Cidr.to_string(block)})"

  defp describe({:route, %{text: text}}), do: "the route \"#{text}\""

  defp alone(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])
end
