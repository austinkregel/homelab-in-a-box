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
  container in the app's space could pass itself off as Traefik. When an old space's network
  is there all the same, no app is told to trust it (`untrusted/0`).

  ## Bridges only

  An overlay network puts no route on the host, and on a Swarm manager Docker chooses its
  addresses. HIAB's own networks are Docker's choice too (`kind/1`).

  ## What is free

  A block that overlaps the subnet of no Docker network and no route of the host
  (`Homelab.Docker.HostRoutes`). Docker itself refuses the first and says nothing about the
  second. When there is no such block, or the routes cannot be read, no network is made, and
  the error says what is in the way and what to change: an address of Docker's choice would
  be the fault this is there to avoid.

  One network is made at a time, so no two get the same block. The host's routes are kept for
  a while (`Homelab.Docker.KnownRoutes`), because reading them takes a container of its own.
  A deploy has them read again before it fails. What cannot wait for that is given what is
  known, and a read goes on in the background for the next time.

  ## Which range

  The one saved in Settings. While none is saved it is the one `HOMELAB_NETWORK_RANGE` names,
  for an operator who has to choose before HIAB makes or moves anything, and without that
  172.16.0.0/16. That is in 172.16.0.0/12, which many apps trust as Docker's, and in none of
  the pools Docker has unless it is given others (`default-address-pools`), so with those
  Docker gives it to no other network.

  The variable is checked against the host as a range from Settings is, and saved
  (`settle/1`). Until then no network gets addresses.

  ## Changing it

  A network keeps its addresses for as long as it is there, and that of a space is never
  made again for them. `renew/1` replaces a route network that has addresses outside its
  half, when no app's container is on it: once the app was stopped.
  """

  alias Homelab.Deployments.{RouteNetwork, SpecBuilder}
  alias Homelab.Docker.{Client, KnownRoutes, Network}
  alias Homelab.Networking.Cidr
  alias Homelab.Settings

  require Logger

  @setting "network_range"
  @variable "HOMELAB_NETWORK_RANGE"
  @default "172.16.0.0/16"

  # Beside the gateway: Traefik and one app, or everything in a space.
  @block_length %{apps: 26, spaces: 24}

  # 32 apps and 8 spaces.
  @smallest_range 20
  @private ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]

  @doc_url "https://github.com/austinkregel/homelab-in-a-box/blob/main/docs/" <>
             "networking.md#network-addresses"
  @where "Settings → Infrastructure → Network addresses"

  @typedoc "What a network of the range is for, which says the half its block is in."
  @type kind :: :apps | :spaces

  @doc "The setting that holds the range."
  @spec setting() :: String.t()
  def setting, do: @setting

  @doc """
  The range in use, as it is saved or `HOMELAB_NETWORK_RANGE` has it. That may be no range to
  use, so a caller has to look at it with `halves/1` or `validate/1`.
  """
  @spec get() :: String.t()
  # An empty text is saved as no value.
  def get, do: Settings.get(@setting, variable() || @default) || ""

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

  @doc """
  The range in use and why an app must not be told to trust its half for apps, or nil when
  it may be: the network of a space is in it, or Docker does not say.

  `put/1` and `settle/1` refuse such a range. The default is used all the same, because the
  apps that have a route network in it, or get one, work: it is in none of Docker's own
  pools, but an operator can have given Docker others that start there, before HIAB chose
  the addresses of spaces.
  """
  @spec untrusted() :: {String.t(), String.t()} | nil
  def untrusted do
    text = get()

    with {:ok, range} <- validate(text), why when why != nil <- untrusted(half(range, :apps)) do
      {text, why}
    else
      _no_range_or_trusted -> nil
    end
  end

  defp untrusted(half) do
    with {:ok, networks} <- networks(),
         [_ | _] = spaces <-
           Enum.filter(networks, &(kind(&1.name) == :spaces and Cidr.overlap?(&1.block, half))) do
      named = Enum.map_join(spaces, ", ", &"#{&1.name} (#{Cidr.to_string(&1.block)})")
      "The network of a space has addresses in it: #{named}."
    else
      [] ->
        nil

      {:error, reason} ->
        "HIAB could not read Docker's networks, so it cannot tell whether that of a space " <>
          "is in it: #{inspect(reason)}."
    end
  end

  # -- choosing another --

  @doc """
  Saves `text` as the range for the networks made from now on. `{:error, message}` when it
  is no range to use, or overlaps a network or a route this host has for something else.
  """
  @spec put(String.t()) :: :ok | {:error, String.t()}
  def put(text) do
    with {:ok, range} <- validate(text),
         {:ok, networks} <- not_saved_unless(networks()),
         {:ok, routes} <- not_saved_unless(KnownRoutes.read_since(KnownRoutes.now())),
         :ok <- clear_of_others(range, networks, routes),
         do: alone(fn -> save(Cidr.to_string(range)) end)
  end

  defp not_saved_unless({:error, reason}),
    do: {:error, "The range was not saved. " <> unreadable(reason)}

  defp not_saved_unless(read), do: read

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

      not private?(range) ->
        {:error,
         "#{text} is not for private networks. Choose a range inside #{Enum.join(@private, ", ")}."}

      true ->
        {:ok, range}
    end
  end

  defp private?(range) do
    Enum.any?(@private, fn text ->
      {:ok, private} = Cidr.parse(text)
      Cidr.covers?(private, range)
    end)
  end

  defp clear_of_others(range, networks, routes) do
    case in_the_way(range, range, networks, routes) do
      [] ->
        :ok

      others ->
        {:error,
         "#{Cidr.to_string(range)} overlaps what this host already has: " <>
           "#{describe_all(others)}. Choose another range."}
    end
  end

  # -- the range of the environment --

  defp variable do
    case @variable |> System.get_env("") |> String.trim() do
      "" -> nil
      text -> text
    end
  end

  @doc "Whether `HOMELAB_NETWORK_RANGE` names the range, and is not checked and saved yet."
  @spec pending?() :: boolean()
  def pending?, do: pending() != nil

  defp pending do
    text = variable()
    if text && Settings.get(@setting, :none) == :none, do: text
  end

  @doc """
  Saves the range `HOMELAB_NETWORK_RANGE` names as the one in use, unless one is saved.
  `{:error, message}` when it is no range to use or overlaps what this host has, which is
  logged once, and while that cannot be told.

  With `:known` it does not wait for the host's routes to be read.
  """
  @spec settle(KnownRoutes.reading()) :: :ok | {:error, String.t()}
  def settle(reading) do
    case pending() do
      nil -> :ok
      text -> settle(text, reading)
    end
  end

  defp settle(text, reading) do
    with {:ok, range} <- validate(text),
         {:read, {:ok, networks}} <- {:read, listed_networks()},
         {:read, {:ok, routes}} <- {:read, readable(routes_now(reading))},
         :ok <- clear_of_others(range, networks, routes) do
      alone(fn -> save_pending(range) end)
    else
      {:read, {:error, message}} -> {:error, message}
      {:error, message} -> refuse(text, message)
    end
  end

  # One can have been saved while the routes were read, in Settings or for another deploy.
  defp save_pending(range) do
    if pending?(), do: save(Cidr.to_string(range)), else: :ok
  end

  defp routes_now(:wait), do: KnownRoutes.read_since(KnownRoutes.now())
  defp routes_now(:known), do: KnownRoutes.get(:known)

  defp refuse(text, why) do
    message =
      "#{@variable} cannot be used. #{why} Correct it in .env and start HIAB again, or " <>
        "choose a range under #{@where}. How: #{@doc_url}"

    if refusal() != {text, message} do
      :persistent_term.put(__MODULE__, {text, message})
      Logger.error("No network is made and no app is moved. " <> message)
    end

    {:error, message}
  end

  @doc """
  What `HOMELAB_NETWORK_RANGE` names and why `settle/1` last refused it, or nil when it did
  not or another range was saved since.
  """
  @spec refusal() :: {String.t(), String.t()} | nil
  def refusal do
    with text when is_binary(text) <- pending(),
         {^text, _message} = refusal <- :persistent_term.get(__MODULE__, nil) do
      refusal
    else
      _none_or_of_another -> nil
    end
  end

  # -- making a network --

  @doc """
  Makes the bridge `name`, a network of `kind`, with the first free block of its half.
  `:ok` too when it is there by now. `{:error, message}`, a text with what to do about it,
  when there is no free block or that cannot be told; anything else that fails is a reason
  that is no text.

  With `:known` it does not wait for the host's routes to be read.
  """
  @spec create(String.t(), kind(), KnownRoutes.reading()) :: :ok | {:error, String.t() | term()}
  def create(name, kind, reading \\ :wait) do
    with_routes(reading, fn range, routes ->
      case inspect_network(name) do
        :not_found -> create_in_free_block(name, kind, {range, routes})
        {:ok, _network} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp create_in_free_block(name, kind, {range, routes} = known) do
    with {:ok, block} <- free_block(kind, range, routes),
         do: create_with(name, kind, block, known)
  end

  defp create_with(name, kind, {first, _length} = block, known) do
    config = %{"Subnet" => Cidr.to_string(block), "Gateway" => Cidr.format_address(first + 1)}
    body = %{"Name" => name, "Driver" => "bridge", "IPAM" => %{"Config" => [config]}}

    case Client.post("/networks/create", body) do
      {:ok, _created} ->
        :ok

      {:error, {:http_error, _status, %{"message" => message}} = reason}
      when is_binary(message) ->
        if message =~ "overlaps",
          do: after_overlap(name, kind, block, known, reason),
          else: failed(reason)

      {:error, reason} ->
        failed(reason)
    end
  end

  # A network that came after the list was read has the block, and the next list has it. When
  # that leaves the same block free, Docker sees something that HIAB does not, and asking
  # again changes nothing.
  defp after_overlap(name, kind, refused, {range, routes} = known, reason) do
    case free_block(kind, range, routes) do
      {:ok, ^refused} -> failed(reason)
      {:ok, block} -> create_with(name, kind, block, known)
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
    with :renew <- to_renew(name), do: with_routes(:wait, &renew_among(name, &1, &2))
  end

  defp renew_among(name, range, routes) do
    with :renew <- to_renew(name),
         {:ok, block} <- free_block(:apps, range, routes),
         :ok <- RouteNetwork.remove(name),
         do: create_with(name, :apps, block, {range, routes})
  end

  defp to_renew(name) do
    with {:ok, %{"Driver" => "bridge"} = network} <- inspect_network(name),
         [_ | _] = blocks <- blocks_of(network),
         {:ok, range} <- usable_range(:wait),
         false <- in_half?(blocks, range),
         {:ok, []} <- apps_on(name) do
      :renew
    else
      {:error, reason} -> {:error, reason}
      _nothing_to_do -> :ok
    end
  end

  defp in_half?(blocks, range), do: Enum.all?(blocks, &Cidr.covers?(half(range, :apps), &1))

  defp apps_on(name) do
    with {:ok, names} <- Network.containers(name),
         do: {:ok, names -- [Homelab.Infrastructure.traefik_container()]}
  end

  # -- what is free --

  @doc """
  The ones of `names`, route networks, that cannot be made or renewed now, and why. Asks
  Docker for its networks once, and does not wait for the host's routes to be read.
  """
  @spec without_room([String.t()]) :: :none | {[String.t()], String.t()}
  def without_room(names) do
    with {:ok, range} <- usable_range(:known), {:ok, networks} <- listed_networks() do
      case names -- in_range(networks, range) do
        [] -> :none
        missing -> without_block(missing)
      end
    else
      {:error, message} -> {names, message}
    end
  end

  defp without_block(names) do
    case with_routes(:known, &free_block(:apps, &1, &2)) do
      {:ok, _block} -> :none
      {:error, message} -> {names, message}
    end
  end

  defp in_range(networks, range) do
    for {name, blocks} <- Enum.group_by(networks, & &1.name, & &1.block),
        in_half?(blocks, range),
        do: name
  end

  # Runs `fun` with the range and the host's routes, one caller at a time. When it finds no
  # free block, a caller that waits has it look again with what the host has now.
  defp with_routes(reading, fun) do
    asked = KnownRoutes.now()

    with {:ok, range} <- usable_range(reading),
         {:ok, routes} <- readable(KnownRoutes.get(reading)),
         {:error, {:none_free, message}} <- alone(fn -> fun.(range, routes) end),
         {:ok, routes} <- look_again(reading, asked, message),
         {:error, {:none_free, message}} <- alone(fn -> fun.(range, routes) end),
         do: {:error, message}
  end

  defp look_again(:wait, asked, _message), do: readable(KnownRoutes.read_since(asked))

  defp look_again(:known, _asked, message) do
    KnownRoutes.ask()
    {:error, message}
  end

  defp readable({:error, :not_read_yet}) do
    {:error,
     "HIAB is reading the routes of this host, to choose addresses that nothing else has."}
  end

  defp readable({:error, reason}), do: {:error, unreadable(reason)}
  defp readable(routes), do: routes

  defp free_block(kind, range, routes) do
    with {:ok, networks} <- listed_networks() do
      taken = Enum.map(networks, & &1.block) ++ Enum.map(routes, & &1.block)

      case range |> half(kind) |> Cidr.first_free(@block_length[kind], taken) do
        {:ok, block} -> {:ok, block}
        :none -> {:error, {:none_free, none_free(kind, range, networks, routes)}}
      end
    end
  end

  defp usable_range(reading) do
    with :ok <- settle(reading), do: saved_range()
  end

  defp saved_range do
    with {:error, message} <- validate(get()) do
      {:error,
       "The range that is saved for networks cannot be used. #{message} Choose another " <>
         "under #{@where}. How: #{@doc_url}"}
    end
  end

  defp listed_networks do
    with {:error, reason} <- networks(), do: {:error, unreadable(reason)}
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

  # -- what is in the way --

  # Everything that overlaps `part` of the range and is not HIAB's own there. A Docker
  # network has a route on the host too, which says nothing its network does not.
  #
  # By address, and not in the order they were listed: a message about the same ones has to
  # be the same (`refuse/2`).
  defp in_the_way(part, range, networks, routes) do
    of_docker = Enum.map(networks, & &1.block)

    for(
      network <- Enum.sort_by(networks, &{&1.block, &1.name}),
      Cidr.overlap?(network.block, part),
      not belongs?(network, range),
      do: {:network, network}
    ) ++
      for route <- Enum.sort_by(routes, &{&1.block, &1.text}),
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

  defp none_free(kind, range, networks, routes) do
    half = half(range, kind)
    others = in_the_way(half, range, networks, routes)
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
