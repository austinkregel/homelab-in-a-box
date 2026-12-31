defmodule Homelab.MailDaemon do
  @moduledoc """
  A mocked Docker daemon that runs what `Homelab.Stalwart` asks of one: helper containers,
  Stalwart's CLI, and a Traefik with certificates.

  What the CLI answers is a function of its arguments and the plan it was given, which
  returns its exit status and what it prints.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Homelab.Factory, only: [insert: 2]
  import Mox, only: [stub: 3]

  alias Homelab.{AcmeStore, FakeDns}
  alias Homelab.Mocks.{DnsProvider, DockerClient}
  alias Homelab.Stalwart.Cli

  @doc "Starts it, and routes the calling process's Docker client to it."
  def start do
    Process.put(:docker_client, DockerClient)

    daemon =
      start_supervised!(
        {Agent,
         fn ->
           %{
             containers: %{},
             calls: [],
             certificates: [],
             copied: nil,
             traefik: {"running", ""},
             refuses_signals?: false,
             networks: %{},
             started_at: "2026-12-31T01:00:00Z",
             health: "healthy",
             cli: &answer/2
           }
         end}
      )

    stub(DockerClient, :get, &get(daemon, &1, &2))
    stub(DockerClient, :post, &post(daemon, &1, &2, &3))
    stub(DockerClient, :post_stream, fn _path, _opts -> :ok end)

    stub(DockerClient, :delete, fn
      "/containers/" <> rest, _opts ->
        [id | _] = String.split(rest, "?")
        note(daemon, {:removed, id})

        for %{id: found, name: name} <- containers(daemon), id in [found, name] do
          update(daemon, found, &Map.put(&1, :removed?, true))
        end

        {:ok, ""}

      "/volumes/" <> name, _opts ->
        note(daemon, {:deleted_volume, name})
        {:ok, ""}
    end)

    stub(DockerClient, :upload_archive, fn id, "/", tar ->
      {:ok, files} = :erl_tar.extract({:binary, tar}, [:memory])
      files = Map.new(files, fn {name, contents} -> {to_string(name), contents} end)
      update(daemon, id, fn c -> Map.update!(c, :files, &Map.merge(&1, files)) end)
      :ok
    end)

    daemon
  end

  @doc """
  Sets up the rest of what `Homelab.Stalwart.Preflight` asks for: certificates that are
  ordered, a zone for `domain`, and an internal DNS provider. Returns that provider, a
  `Homelab.FakeDns`.
  """
  def ready_for_mail!(domain) do
    for {key, value} <- [{"acme_email", "ops@example.com"}, {"acme_dns_api_token", "token"}],
        do: setting(key, value)

    insert(:dns_zone, name: domain)
    stub(DnsProvider, :display_name, fn -> "UniFi Network" end)
    FakeDns.start()
  end

  @doc "Has the setting `key` be `value`, or unset when it is nil, for this test."
  def setting(key, nil), do: :ets.delete(:homelab_settings_cache, key)

  def setting(key, value) do
    :ets.insert(:homelab_settings_cache, {key, value})
    on_exit(fn -> :ets.delete(:homelab_settings_cache, key) end)
  end

  @doc "Has the CLI answer with `fun`, given its arguments and its plan."
  def answer_cli(daemon, fun), do: Agent.update(daemon, &%{&1 | cli: fun})

  # What the CLI prints for a new key.
  defp answer(["create", "ApiKey" | _], _plan),
    do: {0, "Created ApiKey e\r\n\r\nCredential\r\n  Secret: API_made\r\n"}

  defp answer(_arguments, _plan), do: {0, ""}

  @doc "Has Traefik hold `certificates`, made by `Homelab.AcmeStore.certificate/3`."
  def traefik_holds(daemon, certificates),
    do: Agent.update(daemon, &%{&1 | certificates: certificates})

  @doc "Has Traefik's container be in the state `status`, with `log`."
  def traefik_is(daemon, status, log \\ ""),
    do: Agent.update(daemon, &%{&1 | traefik: {status, log}})

  @doc "Has `container` be on networks with these gateways, by the id of the network."
  def on_networks(daemon, container, gateways),
    do: Agent.update(daemon, &put_in(&1, [:networks, container], gateways))

  defp networks(daemon, container) do
    gateways = Agent.get(daemon, &Map.get(&1.networks, container, %{}))

    endpoints =
      Map.new(gateways, fn {id, gateway} ->
        {"net-" <> id, %{"NetworkID" => id, "Gateway" => gateway, "IPv6Gateway" => ""}}
      end)

    %{"Networks" => endpoints}
  end

  @doc "Has its containers have been started at `at`, and be `health` since."
  def started(daemon, at, health \\ "healthy"),
    do: Agent.update(daemon, &%{&1 | started_at: at, health: health})

  @doc "Whether sending a signal to a container fails."
  def refuse_signals(daemon, refuses?),
    do: Agent.update(daemon, &%{&1 | refuses_signals?: refuses?})

  @doc "The certificate and key in the mail server's volume, or nil."
  def copied(daemon), do: Agent.get(daemon, & &1.copied)

  @doc "Every container that was created, oldest first: its body, its files, and more."
  def containers(daemon),
    do: daemon |> Agent.get(&Map.values(&1.containers)) |> Enum.sort_by(& &1.number)

  @doc "Has it hold a helper for `purpose` that somebody else made."
  def leave(daemon, purpose) do
    {:ok, %{"Id" => id}} =
      post(
        daemon,
        "/containers/create",
        %{"Image" => "a", "Labels" => %{"homelab.helper" => purpose}},
        []
      )

    id
  end

  @doc "The containers that were not removed."
  def left(daemon), do: Enum.reject(containers(daemon), & &1.removed?)

  @doc "The runs of the CLI, as `{arguments, plan}`."
  def cli_runs(daemon) do
    for %{body: %{"Image" => image, "Cmd" => ["--no-color" | arguments]}} = container <-
          containers(daemon),
        image == Cli.image(),
        do: {arguments, container.files["plan.ndjson"]}
  end

  @doc "What was asked of it, oldest first."
  def calls(daemon), do: Agent.get(daemon, &Enum.reverse(&1.calls))

  defp get(daemon, path, _opts) do
    cond do
      path == AcmeStore.path() -> AcmeStore.archive(Agent.get(daemon, & &1.certificates))
      String.starts_with?(path, "/containers/json?") -> {:ok, labelled(daemon, path)}
      path == "/info" -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      String.starts_with?(path, "/networks/macvlan") -> {:ok, %{"Driver" => "macvlan"}}
      String.starts_with?(path, "/networks/overlay") -> {:ok, %{"Driver" => "overlay"}}
      path == "/networks/docker_gwbridge" -> {:ok, gwbridge()}
      String.starts_with?(path, "/networks/") -> {:ok, %{"Driver" => "bridge"}}
      String.starts_with?(path, "/images/") -> {:ok, %{"Id" => "sha256:1"}}
      true -> container(daemon, String.split(path, ["/", "?"], trim: true))
    end
  end

  defp gwbridge,
    do: %{"Driver" => "bridge", "IPAM" => %{"Config" => [%{"Gateway" => "172.18.0.1"}]}}

  # Every label that is asked for has to be there, as the daemon does it.
  defp labelled(daemon, path) do
    %{"filters" => filters} = path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    %{"label" => wanted} = Jason.decode!(filters)

    for %{id: id, body: body} <- left(daemon),
        labels = for({key, value} <- body["Labels"] || %{}, do: "#{key}=#{value}"),
        wanted -- labels == [],
        do: %{"Id" => id}
  end

  defp container(daemon, ["containers", "homelab-traefik", what | _]) do
    {status, log} = Agent.get(daemon, & &1.traefik)
    networks = networks(daemon, "homelab-traefik")

    if what == "json",
      do: {:ok, %{"State" => %{"Status" => status}, "NetworkSettings" => networks}},
      else: {:ok, log}
  end

  defp container(daemon, ["containers", id, "json" | _]) do
    state = %{
      "Status" => "running",
      "Running" => true,
      "StartedAt" => Agent.get(daemon, & &1.started_at),
      "Health" => %{"Status" => Agent.get(daemon, & &1.health)}
    }

    {:ok, %{"State" => state, "NetworkSettings" => networks(daemon, id)}}
  end

  defp container(daemon, ["containers", id, "logs" | _]),
    do: {:ok, Agent.get(daemon, & &1.containers[id].log)}

  defp container(_daemon, path), do: {:error, {:not_found, Enum.join(path, "/")}}

  defp post(daemon, "/containers/create" <> name, body, _opts) do
    number = System.unique_integer([:positive, :monotonic])
    id = "container#{number}"
    name = String.replace_prefix(name, "?name=", "")

    made = %{
      id: id,
      name: name,
      number: number,
      body: body,
      files: %{},
      log: "",
      removed?: false
    }

    Agent.update(daemon, &put_in(&1, [:containers, id], made))
    {:ok, %{"Id" => id}}
  end

  defp post(daemon, "/containers/" <> rest = path, _body, _opts) do
    note(daemon, {:post, path})

    case String.split(rest, ["/", "?"]) do
      [id, "wait"] ->
        {:ok, %{"StatusCode" => run(daemon, id)}}

      [_id, "kill" | _] ->
        if Agent.get(daemon, & &1.refuses_signals?),
          do: {:error, {:http_error, 500, "no"}},
          else: {:ok, ""}

      _ ->
        {:ok, ""}
    end
  end

  # The function that answers runs in the caller, where a failed assertion of a test counts.
  defp run(daemon, id) do
    %{containers: %{^id => container}, cli: cli} = Agent.get(daemon, & &1)

    case container.body do
      %{"Image" => image, "Cmd" => ["--no-color" | arguments]} ->
        true = image == Cli.image()
        {status, output} = cli.(arguments, container.files["plan.ndjson"])
        update(daemon, id, &Map.put(&1, :log, output))
        status

      _helper ->
        copy_certificate(daemon, id, container.files)
        0
    end
  end

  # What the script of `Homelab.Stalwart.Certificate` does.
  defp copy_certificate(daemon, id, %{"new/cert.pem" => certificate, "new/key.pem" => key}) do
    if copied(daemon) && copied(daemon).certificate == certificate do
      update(daemon, id, &Map.put(&1, :log, "same\r\n"))
    else
      Agent.update(daemon, &%{&1 | copied: %{certificate: certificate, key: key}})
    end
  end

  defp copy_certificate(_daemon, _id, _files), do: :ok

  defp note(daemon, call), do: Agent.update(daemon, &%{&1 | calls: [call | &1.calls]})

  defp update(daemon, id, fun) do
    Agent.update(daemon, fn state ->
      if is_map_key(state.containers, id),
        do: update_in(state, [:containers, id], fun),
        else: state
    end)
  end
end
