defmodule Homelab.BackupDaemon do
  @moduledoc """
  A Docker client for backup tests: a daemon whose volumes and folders are directories in
  the test's own temporary directory.

  It answers what `Homelab.Backups.Contents` and `Homelab.Backups.Restore` ask of helper
  containers. It does not run their scripts: it knows each by what is in it and answers
  for it, so nothing here says a script is right. The `:integration` tests do, against a
  real daemon (`Homelab.Backups.AppDataDaemonTest`).

  Anything else is `Homelab.Docker.PlainEngineClient`'s to answer. `Homelab.BackupTarget`
  starts it and sets it as the app's client.
  """

  @behaviour Homelab.Behaviours.DockerClient

  use Agent

  alias Homelab.Docker.PlainEngineClient

  @containers "/containers/"

  def start_link(base) do
    Agent.start_link(
      fn -> %{base: base, sources: %{}, helpers: %{}, running: [], calls: []} end,
      name: __MODULE__
    )
  end

  @doc """
  Adds a volume or folder called `source` and returns the directory that holds its files.

    * `:filesystem` - what it is on (default `"ext4"`)
    * `:inside` - filesystems mounted inside it, as `{relative path, filesystem}`
    * `:kind` - `:dir` (default), `:file` or `:other`
  """
  def put_source(source, opts \\ []) do
    dir = Agent.get(__MODULE__, &Path.join([&1.base, "host", Base.url_encode64(source)]))
    File.mkdir_p!(dir)

    entry = %{
      dir: dir,
      filesystem: Keyword.get(opts, :filesystem, "ext4"),
      inside: Keyword.get(opts, :inside, []),
      kind: Keyword.get(opts, :kind, :dir)
    }

    Agent.update(__MODULE__, &put_in(&1, [:sources, source], entry))
    dir
  end

  @doc "Takes a volume or folder away from the daemon."
  def drop_source(source) do
    Agent.update(__MODULE__, fn state ->
      %{state | sources: Map.delete(state.sources, source)}
    end)
  end

  @doc "Sets the containers the daemon lists as running, in the Engine API's form."
  def put_running(containers), do: Agent.update(__MODULE__, &%{&1 | running: containers})

  @doc "Every request so far, oldest first, as `{verb, path}`."
  def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

  @doc "The bodies of the helpers created and not yet removed."
  def helpers, do: Agent.get(__MODULE__, &Enum.map(&1.helpers, fn {_id, helper} -> helper end))

  # -- the client --

  @impl true
  def get(path, opts \\ []) do
    log(:get, path)

    case path do
      "/info" -> {:ok, %{"DockerRootDir" => "/var/lib/docker"}}
      "/images/" <> _ -> {:ok, %{"Id" => "sha256:helper"}}
      "/volumes/" <> name -> volume(URI.decode(name))
      "/containers/json" -> {:ok, Agent.get(__MODULE__, & &1.running)}
      @containers <> rest -> container(String.split(rest, ["/", "?"]), path, opts)
      _ -> PlainEngineClient.get(path, opts)
    end
  end

  defp volume(name) do
    if source(name), do: {:ok, %{"Name" => name}}, else: {:error, {:not_found, %{}}}
  end

  defp container([id, "logs" | _], path, opts) do
    case helper(id) do
      nil -> PlainEngineClient.get(path, opts)
      %{log: log} -> {:ok, log}
    end
  end

  defp container([id, "json"], path, opts) do
    if Enum.any?(Agent.get(__MODULE__, & &1.running), &(&1["Id"] == id)),
      do: {:ok, %{"Id" => id, "State" => %{"Running" => true}}},
      else: PlainEngineClient.get(path, opts)
  end

  defp container(_other, path, opts), do: PlainEngineClient.get(path, opts)

  @impl true
  def post(path, body \\ nil, opts \\ []) do
    log(:post, path)

    case String.split(path, ["/", "?"], trim: true) do
      ["containers", "create"] -> create(body)
      ["containers", id, action | _] -> act(helper(id), id, action, path, body, opts)
      _ -> PlainEngineClient.post(path, body, opts)
    end
  end

  defp create(%{"HostConfig" => %{"Mounts" => mounts}} = body) do
    missing =
      Enum.find(mounts, fn mount -> mount["Source"] && source(mount["Source"]) == nil end)

    if missing do
      {:error, {:http_error, 400, %{"message" => "no such source: #{missing["Source"]}"}}}
    else
      id = "helper-#{System.unique_integer([:positive])}"
      helper = %{id: id, mounts: mounts, labels: body["Labels"], script: nil, log: ""}
      Agent.update(__MODULE__, &put_in(&1, [:helpers, id], helper))
      {:ok, %{"Id" => id}}
    end
  end

  defp act(nil, _id, _action, path, body, opts), do: PlainEngineClient.post(path, body, opts)
  defp act(_helper, _id, "stop", _path, _body, _opts), do: {:ok, nil}
  defp act(_helper, _id, "wait", _path, _body, _opts), do: {:ok, %{"StatusCode" => 0}}

  defp act(helper, id, "start", _path, _body, _opts) do
    "echo " <> rest = helper.script
    [marker, script] = String.split(rest, "\n", parts: 2)
    output = run(script, helper)
    log = String.replace("#{marker}\n#{output}", "\n", "\r\n")
    Agent.update(__MODULE__, &put_in(&1, [:helpers, id, :log], log))
    {:ok, nil}
  end

  @impl true
  def delete(path, opts \\ []) do
    log(:delete, path)

    case String.split(path, ["/", "?"], trim: true) do
      ["containers", "helper-" <> _ = id | _] ->
        removed = helper(id)
        Agent.update(__MODULE__, &%{&1 | helpers: Map.delete(&1.helpers, id)})
        if removed, do: {:ok, nil}, else: {:error, {:not_found, %{}}}

      _ ->
        PlainEngineClient.delete(path, opts)
    end
  end

  @impl true
  def upload_archive(id, "/", tar) do
    {:ok, files} = :erl_tar.extract({:binary, tar}, [:memory])

    with {_name, script} <- List.keyfind(files, ~c"hiab-step.sh", 0),
         do: Agent.update(__MODULE__, &put_in(&1, [:helpers, id, :script], script))

    :ok
  end

  @impl true
  def get_stream(@containers <> rest, acc, fun, _opts \\ []) do
    [id | _] = String.split(rest, "/")
    tar = in_scratch(fn path -> write_tar(path, helper(id)) end)

    fold(tar, acc, fun)
  end

  # In pieces that do not line up with the tar's blocks, as they come off a socket.
  defp fold(<<>>, acc, _fun), do: {:ok, acc}

  defp fold(tar, acc, fun) do
    size = min(byte_size(tar), 1000)
    <<chunk::binary-size(size), rest::binary>> = tar

    case fun.(chunk, acc) do
      {:cont, acc} -> fold(rest, acc, fun)
      {:halt, reason} -> {:error, reason}
    end
  end

  @impl true
  def put_stream(@containers <> rest, chunks, _opts \\ []) do
    [id | _] = String.split(rest, "/")
    tar = chunks |> Enum.to_list() |> IO.iodata_to_binary()

    in_scratch(fn path ->
      File.mkdir_p!(path)
      :ok = :erl_tar.extract({:binary, tar}, cwd: String.to_charlist(path))

      for {index, dir} <- parts(helper(id)), do: File.cp_r!(Path.join([path, "hiab", index]), dir)
      <<>>
    end)

    :ok
  end

  @impl true
  def post_stream(path, opts \\ []), do: PlainEngineClient.post_stream(path, opts)

  @impl true
  def stream_events(filters \\ %{}, opts \\ []),
    do: PlainEngineClient.stream_events(filters, opts)

  @impl true
  def build(query, context, on_event), do: PlainEngineClient.build(query, context, on_event)

  @impl true
  def push(image, opts \\ []), do: PlainEngineClient.push(image, opts)

  # -- what the scripts would have done --

  defp run(script, helper) do
    cond do
      script =~ "==mounts" -> probe(helper)
      script =~ "wc -c" -> Enum.map_join(parts(helper), "", &count/1)
      script =~ ~r/^mkdir "/m -> each(helper, &move_aside/1)
      script =~ ~r/^if \[ -d "/m -> each(helper, &put_back/1)
      script =~ ~r/^rm -rf "/m -> each(helper, &File.rm_rf!(&1 <> ".previous"))
      true -> ""
    end
  end

  defp probe(%{mounts: mounts}) do
    found =
      for %{"Source" => name, "Target" => target} <- mounts,
          source = source(name),
          {path, filesystem, kind} <-
            [{target, source.filesystem, source.kind}] ++
              for({relative, fs} <- source.inside, do: {Path.join(target, relative), fs, :dir}),
          do: {String.replace(path, " ", "\\040"), filesystem, kind}

    table =
      for {{path, filesystem, _kind}, i} <- Enum.with_index(found, 100),
          do: "#{i} 1 8:1 /x #{path} rw,relatime master:1 - #{filesystem} /dev/sda1 rw\n"

    kinds = for {path, _filesystem, kind} <- found, do: "#{kind} #{path}\n"

    "nodev\ttmpfs\nnodev\tcifs\n\text4\n\txfs\n==mounts\n#{table}==kinds\n#{kinds}"
  end

  defp count({index, dir}), do: "#{index} #{length(tree(dir)) + 1}\n"

  defp tree(dir), do: Path.wildcard(Path.join(dir, "**"), match_dot: true)

  defp move_aside(dir) do
    File.rename!(dir, dir <> ".previous")
    File.mkdir_p!(dir)
  end

  defp put_back(dir) do
    if File.dir?(dir <> ".previous") do
      File.rm_rf!(dir)
      File.rename!(dir <> ".previous", dir)
    end
  end

  defp each(helper, fun) do
    for {_index, dir} <- parts(helper), do: fun.(dir)
    ""
  end

  # A volume with no source is an empty one of the helper's own.
  defp parts(%{mounts: mounts}) do
    for %{"Source" => name, "Target" => "/hiab/" <> index} <- mounts,
        do: {index, source(name).dir}
  end

  defp write_tar(path, helper) do
    File.mkdir_p!(Path.join(path, "hiab"))
    for {index, dir} <- parts(helper), do: File.cp_r!(dir, Path.join([path, "hiab", index]))
    {tar, 0} = System.cmd("tar", ["-cf", "-", "-C", path, "hiab"])
    tar
  end

  defp in_scratch(fun) do
    base = Agent.get(__MODULE__, & &1.base)
    path = Path.join(base, "scratch-#{System.unique_integer([:positive])}")

    try do
      fun.(path)
    after
      File.rm_rf!(path)
    end
  end

  defp source(name), do: Agent.get(__MODULE__, & &1.sources[name])
  defp helper(id), do: Agent.get(__MODULE__, & &1.helpers[id])
  defp log(verb, path), do: Agent.update(__MODULE__, &%{&1 | calls: [{verb, path} | &1.calls]})
end
