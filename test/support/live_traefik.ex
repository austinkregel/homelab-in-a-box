defmodule Homelab.LiveTraefik do
  @moduledoc """
  Asks a Traefik on a test daemon what `Homelab.Infrastructure.TraefikAccess` asks HIAB's,
  for the `:integration` tests of apps' networks (`Homelab.LiveApp.start_traefik!/2`).

  The test runs outside the daemon and cannot connect to Traefik's address, so the
  questions are asked from a container on HIAB's network, where HIAB would be.
  """

  import ExUnit.Assertions

  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Infrastructure.TraefikAccess
  alias Homelab.{Infrastructure, LiveApp, LiveStack, SwarmTestDaemon}

  @asker "hiabtest-asker"
  @image "python:3-alpine"

  @connect """
  import socket, sys
  try:
      socket.create_connection((sys.argv[1], int(sys.argv[2])), 3).close()
      print("open")
  except OSError as error:
      print("closed:", error)
  """

  # The status of `https://<host>/` at an address, which is asked for the host by name.
  @status """
  import http.client, socket, ssl, sys
  context = ssl.create_default_context()
  context.check_hostname = False
  context.verify_mode = ssl.CERT_NONE
  host = sys.argv[1]
  connection = http.client.HTTPSConnection(host, timeout=5, context=context)
  raw = socket.create_connection((sys.argv[2], 443), 5)
  connection.sock = context.wrap_socket(raw, server_hostname=host)
  connection.request("GET", "/")
  print(connection.getresponse().status)
  """

  @api """
  import sys, urllib.error, urllib.request
  try:
      print(urllib.request.urlopen("http://homelab-traefik:8080" + sys.argv[1], timeout=5).read().decode())
  except urllib.error.HTTPError as error:
      print("status", error.code)
  """

  @doc "Starts the container that asks, on HIAB's network."
  def start_asker! do
    SwarmTestDaemon.pull!(@image)

    LiveStack.start_container!(@asker, %{
      "Image" => @image,
      "Cmd" => ["sleep", "100000"],
      "HostConfig" => %{"NetworkMode" => Infrastructure.internal_network()}
    })
  end

  @doc "`open`, or `closed: ` and why, for a TCP connection out of `container`."
  def connect(container, host, port), do: python(container, @connect, [host, to_string(port)])

  @doc """
  The status Traefik answers `https://<host>/` with, or that it does not. Asked from
  `container`, at `address`: the host's, where Traefik publishes its port, for a container
  on none of Traefik's networks.
  """
  def status(host, container \\ @asker, address \\ "homelab-traefik") do
    case Integer.parse(python(container, @status, [host, address])) do
      {status, ""} -> {:ok, status}
      _ -> {:error, :no_answer}
    end
  end

  def ready do
    case api("/api/version") do
      %{"Version" => _} -> :ok
      _ -> {:error, :traefik_not_running}
    end
  end

  @doc """
  See `TraefikAccess.backends/3`. A test that sets `config :homelab, Homelab.LiveTraefik,
  asked: fun` has `fun` called first, in the process that asks.
  """
  def backends(protocol, name) do
    asked = Application.get_env(:homelab, __MODULE__, [])[:asked]
    if asked, do: asked.()

    case api("/api/#{protocol}/services/#{name}@#{SpecBuilder.traefik_provider()}") do
      %{"loadBalancer" => %{"servers" => servers}} ->
        {:ok, Enum.map(servers, &URI.parse(&1["url"]).host)}

      %{"loadBalancer" => _} ->
        {:ok, []}

      _ ->
        {:error, :no_route}
    end
  end

  def router?(name) do
    TraefikAccess.router?(name,
      get: fn path ->
        case Jason.decode(python(@asker, @api, [path])) do
          {:ok, answer} -> {:ok, answer}
          {:error, _status} -> {:error, {:traefik_api, 404}}
        end
      end
    )
  end

  def up_to_date, do: Infrastructure.traefik_up_to_date()

  def reach(host) do
    with {:ok, status} <- status(host), do: {:ok, %{served_by: :app, status: status}}
  end

  defp api(path) do
    case Jason.decode(python(@asker, @api, [path])) do
      {:ok, answer} -> answer
      {:error, _} -> nil
    end
  end

  defp python(container, script, args) do
    assert {_code, output} = LiveApp.exec!(container, ["python", "-c", script | args])
    output
  end
end
