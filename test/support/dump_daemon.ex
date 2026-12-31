defmodule Homelab.DumpDaemon do
  @moduledoc """
  A Docker client for tests of HIAB's own backup: a daemon whose helper container "dumps"
  bytes the test chose.

  It answers what `Homelab.Backups.Instance.PostgresTools` asks for a backup and records it.
  Nothing here says the dump command is right: the `:integration` tests do that, against a
  real daemon and real servers.
  """

  @behaviour Homelab.Behaviours.DockerClient

  use Agent

  alias Homelab.Docker.PlainEngineClient

  @helper "dump-helper"

  def start_link(dump) do
    Agent.start_link(
      fn ->
        %{
          dump: dump,
          exit: {0, ""},
          cut: 0,
          remove: :ok,
          image: :present,
          during: fn -> :ok end,
          body: nil,
          files: %{},
          script: nil,
          removed: 0
        }
      end,
      name: __MODULE__
    )
  end

  @doc "Starts it and makes it the app's Docker client for the test."
  def use!(dump) do
    ExUnit.Callbacks.start_supervised!({__MODULE__, dump})
    previous = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, __MODULE__)
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:homelab, :docker_client, previous) end)
  end

  @doc """
  Changes how it behaves:

    * `:exit` - the dump's exit status and what it printed
    * `:cut` - how many bytes are missing from the end of the tar it sends
    * `:remove` - `:ok`, or the error removing the helper gives
    * `:image` - `:present`, or the error looking for the image gives
    * `:during` - called while the dump runs
  """
  def put(changes), do: Agent.update(__MODULE__, &Map.merge(&1, Map.new(changes)))

  @doc "The body the helper was created from."
  def body, do: Agent.get(__MODULE__, & &1.body)

  @doc "The files put in the helper, by path."
  def files, do: Agent.get(__MODULE__, & &1.files)

  @doc "The last script the helper was given."
  def script, do: Agent.get(__MODULE__, & &1.script)

  @doc "How many times a helper was removed."
  def removed, do: Agent.get(__MODULE__, & &1.removed)

  @impl true
  def get(path, opts \\ [])

  def get("/images/" <> _, _opts) do
    case Agent.get(__MODULE__, & &1.image) do
      :present -> {:ok, %{"Id" => "sha256:postgres"}}
      error -> error
    end
  end

  def get("/containers/#{@helper}/logs" <> _, _opts) do
    %{script: script, exit: {_status, output}} = Agent.get(__MODULE__, & &1)
    ["echo " <> marker | _] = String.split(script, "\n")
    {:ok, String.replace("#{marker}\n#{output}", "\n", "\r\n")}
  end

  # No helper is left from before.
  def get("/containers/json?" <> _, _opts), do: {:ok, []}
  def get(path, opts), do: PlainEngineClient.get(path, opts)

  @impl true
  def post(path, body \\ nil, opts \\ [])

  def post("/containers/create", body, _opts) do
    Agent.update(__MODULE__, &%{&1 | body: body})
    {:ok, %{"Id" => @helper}}
  end

  def post("/containers/#{@helper}/wait", _body, _opts) do
    %{during: during, exit: {status, _output}} = Agent.get(__MODULE__, & &1)
    during.()
    {:ok, %{"StatusCode" => status}}
  end

  def post("/containers/#{@helper}/" <> _, _body, _opts), do: {:ok, nil}
  def post(path, body, opts), do: PlainEngineClient.post(path, body, opts)

  @impl true
  def delete(path, opts \\ [])

  def delete("/containers/#{@helper}" <> _, _opts) do
    case Agent.get(__MODULE__, & &1.remove) do
      :ok ->
        Agent.update(__MODULE__, &%{&1 | removed: &1.removed + 1})
        {:ok, nil}

      error ->
        error
    end
  end

  def delete(path, opts), do: PlainEngineClient.delete(path, opts)

  @impl true
  def upload_archive(@helper, "/", tar) do
    {:ok, files} = :erl_tar.extract({:binary, tar}, [:memory])
    files = Map.new(files, fn {name, contents} -> {to_string(name), contents} end)
    {script, files} = Map.pop(files, "hiab-step.sh")

    Agent.update(__MODULE__, fn state ->
      %{state | files: Map.merge(state.files, files), script: script || state.script}
    end)
  end

  @impl true
  def get_stream("/containers/#{@helper}/archive?path=/hiab/database.dump", acc, fun, _opts) do
    %{dump: dump, cut: cut} = Agent.get(__MODULE__, & &1)
    tar = tar(dump)
    fold(binary_part(tar, 0, byte_size(tar) - cut), acc, fun)
  end

  defp fold(<<>>, acc, _fun), do: {:ok, acc}

  defp fold(tar, acc, fun) do
    size = min(byte_size(tar), 1000)
    <<chunk::binary-size(size), rest::binary>> = tar

    case fun.(chunk, acc) do
      {:cont, acc} -> fold(rest, acc, fun)
      {:halt, reason} -> {:error, reason}
    end
  end

  defp tar(bytes) do
    path = Path.join(System.tmp_dir!(), "hiab-dump-#{System.unique_integer([:positive])}.tar")

    try do
      :ok = :erl_tar.create(String.to_charlist(path), [{~c"database.dump", bytes}])
      File.read!(path)
    after
      File.rm(path)
    end
  end

  @impl true
  def put_stream(path, chunks, opts \\ [])
  def put_stream("/containers/#{@helper}/archive" <> _, chunks, _opts), do: Stream.run(chunks)
  def put_stream(path, chunks, opts), do: PlainEngineClient.put_stream(path, chunks, opts)

  @impl true
  def post_stream(path, opts \\ []), do: PlainEngineClient.post_stream(path, opts)

  @impl true
  def stream_events(filters \\ %{}, opts \\ []),
    do: PlainEngineClient.stream_events(filters, opts)

  @impl true
  def build(query, context, on_event), do: PlainEngineClient.build(query, context, on_event)

  @impl true
  def push(image, opts \\ []), do: PlainEngineClient.push(image, opts)
end
