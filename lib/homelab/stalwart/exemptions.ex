defmodule Homelab.Stalwart.Exemptions do
  @moduledoc """
  Keeps Stalwart from blocking the address that the apps on this machine share.

  Stalwart blocks an address after too many wrong passwords or refused recipients. A container
  that connects to a port of the host reaches it from the gateway of a network it is on, so it
  sees every app at one address, and one app would shut the others out. A device on the network
  has an address of its own, and is still blocked.

  Which gateway that is changes with the networks of its container. An app that goes through
  Traefik is seen at a gateway of Traefik, and one on the host's network at the address of the
  host. So all of these are exempted, and `follow/1` is called again and again to notice when
  they change. An exemption also ends a block that is there already.
  """

  require Logger

  alias Homelab.Docker.Client
  alias Homelab.{Networking, Repo, Stalwart}
  alias Homelab.Services.ActivityLog
  alias Homelab.Stalwart.{Cli, Plan, Server}

  @typedoc "What Stalwart was told last, or nil when that is not known."
  @type done :: term()

  @doc """
  Tells Stalwart which addresses to exempt, unless it is what `done` says. Does nothing while
  it does not run. A failure is kept for the Mail page and goes on the Activity feed.
  """
  @spec follow(done()) :: {:ok, done()} | {:error, term()}
  def follow(done) do
    case Stalwart.server() do
      %Server{set_up_at: %DateTime{}, deployment: %{external_id: id}} = server
      when is_binary(id) ->
        follow(server, id, done)

      _ ->
        {:ok, nil}
    end
  end

  defp follow(server, id, done) do
    with {:ok, %{"State" => %{"Health" => %{"Status" => "healthy"}}} = container} <- inspected(id),
         {:ok, traefik} <- inspected("homelab-traefik") do
      now =
        {id, container["State"]["StartedAt"], endpoints(container) ++ endpoints(traefik),
         Networking.host_ip()}

      if now == done, do: {:ok, done}, else: tell(server, id, now)
    else
      # The exemptions are stored in it, and are looked at again once it runs.
      {:ok, _does_not_run} ->
        {:ok, nil}

      {:error, reason} ->
        Logger.warning("Docker did not say which networks Stalwart is on: #{inspect(reason)}")
        {:ok, done}
    end
  end

  defp inspected(container) do
    case Client.get("/containers/#{container}/json") do
      {:error, {:not_found, _}} -> {:ok, %{}}
      answer -> answer
    end
  end

  defp endpoints(container) do
    for {_name, endpoint} <- get_in(container, ["NetworkSettings", "Networks"]) || %{},
        do: {endpoint["NetworkID"], [endpoint["Gateway"], endpoint["IPv6Gateway"]]}
  end

  defp tell(server, id, {_id, _started_at, endpoints, host} = now) do
    result =
      with {:ok, gateways} <- gateways(endpoints),
           {:ok, login} <- Server.login(server),
           {:ok, exempted} <- Cli.query(id, login, "AllowedIp", ["address", "reason"]),
           addresses = Enum.uniq(gateways ++ List.wrap(host)) -- of_the_operator(exempted),
           :ok <- Cli.apply(id, login, Plan.exemptions(addresses)),
           # It reads them when it starts, and when it is told to.
           do: Cli.apply(id, login, Plan.reload())

    case result do
      :ok ->
        record!(server, nil)
        {:ok, now}

      {:error, reason} ->
        # A release or a backup can have stopped it in between.
        if still_runs?(now), do: failed(server, reason), else: {:ok, nil}
    end
  end

  defp still_runs?({id, started_at, _endpoints, _host}) do
    match?(
      {:ok, %{"State" => %{"StartedAt" => ^started_at, "Health" => %{"Status" => "healthy"}}}},
      inspected(id)
    )
  end

  defp failed(server, reason) do
    message = Stalwart.describe(reason)

    if server.exemption_error == nil do
      ActivityLog.error(
        "mail",
        "Stalwart was not told to let the apps on this machine in: #{message}",
        %{deployment_id: server.deployment_id}
      )
    end

    record!(server, message)
    {:error, reason}
  end

  # An address is exempted once. The ones somebody added in the web admin stay theirs.
  defp of_the_operator(exempted),
    do: for(row <- exempted, row["reason"] != Plan.exemption_reason(), do: row["address"])

  defp gateways(endpoints) do
    Enum.reduce_while(endpoints, {:ok, []}, fn {network, gateways}, {:ok, found} ->
      case of_this_host(network, gateways) do
        {:ok, own} -> {:cont, {:ok, found ++ Enum.reject(own, &(&1 in [nil, ""]))}}
        {:error, reason} -> {:halt, {:error, {:networks_not_read, reason}}}
      end
    end)
  end

  # An overlay has no gateway. The ports of a container on one are published through a bridge
  # of the daemon's own. On a network of any other driver the gateway is a router.
  defp of_this_host(network, gateways) do
    case Client.get("/networks/#{network}") do
      {:ok, %{"Driver" => "bridge"}} ->
        {:ok, gateways}

      {:ok, %{"Driver" => "overlay"}} ->
        with {:ok, bridge} <- Client.get("/networks/docker_gwbridge"),
             do: {:ok, for(config <- bridge["IPAM"]["Config"] || [], do: config["Gateway"])}

      {:ok, _other} ->
        {:ok, []}

      {:error, _reason} = error ->
        error
    end
  end

  defp record!(server, message),
    do: server |> Ecto.Changeset.change(exemption_error: message) |> Repo.update!()
end
