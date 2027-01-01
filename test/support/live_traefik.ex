defmodule Homelab.LiveTraefik do
  @moduledoc """
  Asks a Traefik on a test daemon what `Homelab.Infrastructure.TraefikAccess` asks HIAB's,
  for the `:integration` tests of apps' networks (`Homelab.LiveApp.start_traefik!/2`).

  The test runs outside the daemon and cannot connect to Traefik's address, so the
  questions are asked from a container on HIAB's network, where HIAB would be.
  """

  import ExUnit.Assertions

  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Docker.Client
  alias Homelab.{Infrastructure, LiveApp, LiveStack, SwarmTestDaemon}
  alias Homelab.Infrastructure.TraefikAccess

  @asker "hiabtest-asker"
  @watcher "hiabtest-watcher"
  @image "python:3-alpine"

  @connect """
  import socket, sys
  try:
      socket.create_connection((sys.argv[1], int(sys.argv[2])), 3).close()
      print("open")
  except OSError as error:
      print("closed:", error)
  """

  # Asks for `https://<host><path>` at an address, which is asked for the host by name, a
  # number of times or for ever. Writes each answer that is another than the one before it:
  # its status, and the page of HIAB's that it is.
  @ask """
  import http.client, itertools, socket, ssl, sys
  context = ssl.create_default_context()
  context.check_hostname = False
  context.verify_mode = ssl.CERT_NONE
  address, host, path, times = sys.argv[1:]

  def ask():
      try:
          connection = http.client.HTTPSConnection(host, timeout=5, context=context)
          raw = socket.create_connection((address, 443), 5)
          connection.sock = context.wrap_socket(raw, server_hostname=host)
          connection.request("GET", path)
          answer = connection.getresponse()
          connection.close()
          return f"{answer.status} {answer.getheader('x-hiab-hold', '')}".strip()
      except OSError:
          return "none"

  last = None
  for _ in itertools.count() if times == "0" else range(int(times)):
      answer = ask()
      if answer != last:
          print(answer, flush=True)
      last = answer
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
    case Integer.parse(python(container, @ask, [address, host, "/", "1"])) do
      {status, _page} -> {:ok, status}
      :error -> {:error, :no_answer}
    end
  end

  @doc """
  The different answers to `times` requests for `https://<host><path>`, such as `200`, or
  `503 closed` for a page of HIAB's (`x-hiab-hold`), and `none`.
  """
  def answers(host, path \\ "/", times \\ 50) do
    @asker
    |> python(@ask, ["homelab-traefik", host, path, to_string(times)])
    |> lines()
    |> Enum.uniq()
  end

  @doc "Asks for `https://<host>/` without a pause from here on, for `watched/0`."
  def watch!(host) do
    LiveStack.start_container!(@watcher, %{
      "Image" => @image,
      "Cmd" => ["python", "-c", @ask, "homelab-traefik", host, "/", "0"],
      "Tty" => true,
      "HostConfig" => %{"NetworkMode" => Infrastructure.internal_network()}
    })
  end

  @doc "What `watch!/1` was answered, each time it changed, as `answers/3` has it."
  def watched do
    assert {:ok, log} = Client.get("/containers/#{@watcher}/logs?stdout=true&stderr=true")
    lines(log)
  end

  defp lines(output), do: String.split(output, ["\r\n", "\n"], trim: true)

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

  def router?(name), do: TraefikAccess.router?(name, get: &get/1)
  def closed_rules, do: TraefikAccess.closed_rules(get: &get/1)

  defp get(path) do
    case Jason.decode(python(@asker, @api, [path])) do
      {:ok, answer} -> {:ok, answer}
      {:error, _status} -> {:error, {:traefik_api, 404}}
    end
  end

  def up_to_date, do: Infrastructure.traefik_up_to_date()

  @doc "See `Homelab.Networking.UrlProbe.reach/2`, which this can stand in for too."
  def reach(host) do
    case host |> answers("/", 1) |> Enum.map(&String.split/1) do
      [["none"]] -> {:error, :no_answer}
      [[status]] -> {:ok, reached(host, status, :app, nil)}
      [[status, page]] -> {:ok, reached(host, status, :hold, page)}
    end
  end

  defp reached(host, status, served_by, page) do
    %{
      url: "https://#{host}/",
      status: String.to_integer(status),
      served_by: served_by,
      hold_state: page
    }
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
