defmodule Homelab.Catalog.Enrichers.ComposeParser do
  @moduledoc """
  Parses docker-compose YAML files to extract structured deployment metadata
  including ports, volumes, environment variables, service dependencies, the network
  namespace a service shares, and the privileged-runtime settings (capabilities,
  devices, sysctls) an app needs to work at all.
  """

  alias Homelab.Deployments.RuntimeSpec

  @doc """
  Options accepted by `parse/2` and `parse_all/2`:

    * `:project_dir` — the absolute host directory the compose file lives in. Compose
      resolves a relative bind source (`./data`) against it, and derives the default
      project name (which prefixes named volumes) from its basename. Without it, a
      relative source is carried through verbatim and will fail validation rather than
      resolve to the wrong place.
  """
  @spec parse(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def parse(yaml_content, opts \\ []) do
    case YamlElixir.read_from_string(yaml_content) do
      {:ok, data} ->
        service = pick_primary_service(data)

        if service do
          extract_service_metadata(service, opts)
        else
          {:ok, empty_result()}
        end

      {:error, reason} ->
        {:error, {:yaml_parse_failed, reason}}
    end
  end

  @spec parse_all(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def parse_all(yaml_content, opts \\ []) do
    case YamlElixir.read_from_string(yaml_content) do
      {:ok, %{"services" => services}} when is_map(services) ->
        extract_all(Enum.to_list(services), opts, [])

      {:ok, _} ->
        {:ok, []}

      {:error, reason} ->
        {:error, {:yaml_parse_failed, reason}}
    end
  end

  @db_names ~w(db database postgres postgresql mysql mariadb redis mongo mongodb memcached)

  @doc """
  The name of the service a bundle is "about" — the first one that is not a datastore.

  Same rule `parse/2` uses to pick its single service, applied to the list `parse_all/2`
  returns. An importer needs this to decide which row is the APP (carrying the domain
  and the operator's advanced settings) and which are its companions; the release saga
  deploys companions first and the app last, so getting it wrong inverts the order.
  """
  def primary_name([]), do: nil

  def primary_name(services) when is_list(services) do
    service =
      Enum.find(services, hd(services), fn svc ->
        String.downcase(to_string(svc[:name] || "")) not in @db_names
      end)

    service[:name]
  end

  defp pick_primary_service(%{"services" => services}) when is_map(services) do
    non_db_services =
      Enum.reject(services, fn {name, _} ->
        String.downcase(name) in @db_names
      end)

    case non_db_services do
      [{_name, service} | _] -> service
      [] -> services |> Map.values() |> List.first()
    end
  end

  defp pick_primary_service(_), do: nil

  defp extract_all([], _opts, acc), do: {:ok, Enum.reverse(acc)}

  defp extract_all([{name, service} | rest], opts, acc) do
    with {:ok, metadata} <- extract_service_metadata(service, opts) do
      named = Map.merge(metadata, %{name: name, image: service["image"] || ""})
      extract_all(rest, opts, [named | acc])
    end
  end

  defp extract_service_metadata(service, opts) do
    with {:ok, command} <- parse_command("command", service["command"]),
         {:ok, entrypoint} <- parse_command("entrypoint", service["entrypoint"]) do
      {:ok, service_metadata(service, opts, command, entrypoint)}
    end
  end

  defp service_metadata(service, opts, command, entrypoint) do
    %{
      ports: parse_ports(service["ports"]),
      volumes: parse_volumes(service["volumes"], opts),
      env: parse_environment(service["environment"]),
      depends_on: parse_depends_on(service["depends_on"]),
      # Whose network namespace this service runs in — `network_mode: service:gluetun`.
      network_mode: parse_network_mode(service["network_mode"]),
      # Kernel privileges. Dropping these was not a neutral omission: a compose file
      # whose service needs NET_ADMIN and /dev/net/tun imported cleanly and produced a
      # template that could never work, with nothing on screen to say why.
      capabilities_add: RuntimeSpec.parse_capabilities(service["cap_add"]),
      capabilities_drop: RuntimeSpec.parse_capabilities(service["cap_drop"]),
      devices: parse_devices(service["devices"]),
      sysctls: RuntimeSpec.parse_sysctls(service["sysctls"]),
      # These three have had a home in the schema all along and were still dropped:
      # `restart_policy_override`, `AppTemplate.command` and `AppTemplate.entrypoint`
      # are written by adoption but never by import, so the same stack adopted and
      # imported produced two different deployments.
      restart: parse_restart(service["restart"]),
      command: command,
      entrypoint: entrypoint
    }
  end

  @doc """
  The namespace donor a `network_mode` names, as `{:service, name}` or
  `{:container, name}`, and nil for everything else.

  `service:` names another service in the same file; `container:` names an existing
  container on the host. The remaining modes (`host`, `bridge`, `none`, a named
  network) share no namespace with a container.
  """
  def parse_network_mode(mode) when is_binary(mode) do
    case String.split(String.trim(mode), ":", parts: 2) do
      ["service", name] when name != "" -> {:service, String.trim(name)}
      ["container", name] when name != "" -> {:container, String.trim(name)}
      _ -> nil
    end
  end

  def parse_network_mode(_mode), do: nil

  # Compose accepts `"/dev/net/tun"`, `"/dev/sda:/dev/xvda"` and
  # `"/dev/ttyUSB0:/dev/ttyUSB0:rw"`, plus a long form. RuntimeSpec.normalize_device/1
  # already understands all of them, so this only has to reject the non-entries.
  defp parse_devices(nil), do: []

  defp parse_devices(devices) when is_list(devices) do
    devices
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> RuntimeSpec.parse_devices()
  end

  defp parse_devices(device) when is_binary(device), do: parse_devices([device])
  defp parse_devices(_devices), do: []

  # Compose's `restart` vocabulary is the Engine's, with one exception: `on-failure`
  # takes an optional retry count (`on-failure:5`), which our restart policy has no
  # field for. Keep the policy and let the platform default of three attempts stand
  # rather than dropping the whole setting over the count.
  @restart_policies ~w(no on-failure always unless-stopped)

  defp parse_restart(nil), do: nil

  defp parse_restart(restart) when is_binary(restart) do
    policy = restart |> String.trim() |> String.split(":") |> List.first()

    if policy in @restart_policies, do: policy
  end

  defp parse_restart(_restart), do: nil

  # `command` and `entrypoint`, as the Compose spec defines them (container_spec.md):
  # `null` uses the image's own value, `[]` and `''` override it to be empty, a list is
  # the exec form, and a string is split into words. nil and `[]` stay apart here, as
  # they do on the template and the deployment: nil inherits, `[]` clears.
  defp parse_command(_key, nil), do: {:ok, nil}

  defp parse_command(_key, command) when is_list(command),
    do: {:ok, Enum.map(command, &to_string/1)}

  defp parse_command(key, command) when is_binary(command) do
    case split_words(command) do
      {:ok, words} -> {:ok, words}
      {:error, reason} -> {:error, {:invalid_command, key, command, reason}}
    end
  end

  defp parse_command(_key, _command), do: {:ok, nil}

  # The string form is split the way Compose splits it, with no shell: compose-go's
  # `ShellCommand` decodes a string with `shellwords.Parse` (types/command.go), from
  # github.com/mattn/go-shellwords v1.0.12 with environment and backtick expansion off.
  # Words are separated by spaces, tabs and newlines; single quotes keep everything
  # literally; double quotes keep everything but a backslash, which escapes the next
  # character there and outside quotes; a quoted empty string is a word of its own.
  #
  # Where that parser does something a shell would not, the string is refused rather
  # than imported differently from what its author meant. At an unquoted `;`, `&`, `|`,
  # `<` or `>` it stops reading and Compose runs only the words before it, and it keeps
  # backticks and `$(...)` as literal text.
  @shell_syntax [";", "&", "|", "<", ">", "`", "(", ")"]

  defp split_words(string), do: split_words(String.graphemes(string), :bare, "", nil, [])

  defp split_words([], :bare, _word, nil, words), do: {:ok, Enum.reverse(words)}
  defp split_words([], :bare, word, _got, words), do: {:ok, Enum.reverse([word | words])}

  defp split_words([], quote, _word, _got, _words) when quote in [:single, :double],
    do: {:error, "a quote is not closed"}

  defp split_words(["\\"], quote, _word, _got, _words) when quote in [:bare, :double],
    do: {:error, "it ends in a backslash with nothing to escape"}

  defp split_words(["\\", char | rest], quote, word, _got, words)
       when quote in [:bare, :double],
       do: split_words(rest, quote, word <> char, :word, words)

  defp split_words(["'" | rest], :bare, word, _got, words),
    do: split_words(rest, :single, word, :word, words)

  defp split_words(["'" | rest], :single, word, _got, words),
    do: split_words(rest, :bare, word, :word, words)

  defp split_words(["\"" | rest], :bare, word, _got, words),
    do: split_words(rest, :double, word, :word, words)

  defp split_words(["\"" | rest], :double, word, _got, words),
    do: split_words(rest, :bare, word, :word, words)

  defp split_words([char | rest], :bare, word, got, words) when char in [" ", "\t", "\n", "\r"] do
    case got do
      nil -> split_words(rest, :bare, "", nil, words)
      :word -> split_words(rest, :bare, "", nil, [word | words])
    end
  end

  defp split_words([char | _rest], :bare, _word, _got, _words) when char in @shell_syntax,
    do:
      {:error,
       "it uses shell syntax (#{char}) that Compose does not run through a shell; " <>
         ~s(write it as ["sh", "-c", "..."] to run it in one)}

  defp split_words([char | rest], quote, word, _got, words),
    do: split_words(rest, quote, word <> char, :word, words)

  defp parse_ports(nil), do: []

  defp parse_ports(ports) when is_list(ports) do
    Enum.flat_map(ports, fn
      port when is_binary(port) ->
        parse_port_string(port)

      port when is_map(port) ->
        internal = to_string(port["target"] || port["container_port"])

        [
          port_map(
            internal,
            to_string(port["published"] || port["host_port"] || port["target"]),
            port["protocol"]
          )
        ]

      port when is_integer(port) ->
        [port_map(to_string(port), to_string(port), nil)]

      _ ->
        []
    end)
  end

  defp parse_ports(_), do: []

  # The `/udp` suffix is CAPTURED, not discarded. It used to be regex-stripped, which
  # turned `"27900:27900/udp"` into a TCP mapping — the one failure that cannot be seen
  # from the imported result, because the port number survives and only the transport is
  # wrong. The stack then deploys clean and the service is silently unreachable.
  defp parse_port_string(port_str) do
    {cleaned, protocol} =
      case String.split(port_str, "/", parts: 2) do
        [spec, proto] -> {spec, proto}
        [spec] -> {spec, nil}
      end

    case String.split(cleaned, ":") do
      [external, internal] ->
        [port_map(String.trim(internal), String.trim(external), protocol)]

      # The HOST IP was discarded here. `127.0.0.1:5432:5432` is the operator saying this
      # database is reachable from the host and nowhere else; dropping the interface
      # republished it on 0.0.0.0, i.e. the whole LAN, and the imported result looked
      # identical because only the interface changed.
      [host_ip, external, internal] ->
        [
          port_map(
            String.trim(internal),
            String.trim(external),
            protocol,
            String.trim(host_ip)
          )
        ]

      [single] ->
        single = String.trim(single)
        [port_map(single, single, protocol)]

      _ ->
        []
    end
  end

  # Compose defaults an unsuffixed port to TCP, same as the daemon does.
  defp port_map(internal, external, protocol, host_ip \\ nil) do
    %{
      "internal" => internal,
      "external" => external,
      "description" => nil,
      "optional" => false,
      "protocol" => normalize_protocol(protocol),
      # nil = every interface, Docker's default.
      "host_ip" => if(host_ip in [nil, "", "0.0.0.0"], do: nil, else: host_ip),
      "role" => Homelab.Catalog.Enrichers.PortRoles.infer(internal)
    }
  end

  defp normalize_protocol(proto) when is_binary(proto) do
    case proto |> String.trim() |> String.downcase() do
      "udp" -> "udp"
      _ -> "tcp"
    end
  end

  defp normalize_protocol(_), do: "tcp"

  defp parse_volumes(nil, _opts), do: []

  defp parse_volumes(volumes, opts) when is_list(volumes) do
    Enum.flat_map(volumes, fn
      vol when is_binary(vol) ->
        parse_volume_string(vol, opts)

      # Long form: %{"type" => "bind", "source" => "./data", "target" => "/var/lib/x",
      #             "read_only" => true}
      vol when is_map(vol) ->
        [
          volume(
            vol["target"] || vol["container_path"],
            vol["source"],
            vol["type"],
            opts,
            vol["read_only"] in [true, "true"]
          )
        ]

      _ ->
        []
    end)
    |> Enum.reject(fn vol -> is_nil(vol["path"]) end)
  end

  defp parse_volumes(_volumes, _opts), do: []

  # `HOST:CONTAINER[:ro]`. The HOST side is the whole point of a compose import -- it is
  # where the data already lives. Dropping it (as this used to) turns every folder mount
  # into a fresh, empty named volume.
  defp parse_volume_string(vol_str, opts) do
    case String.split(vol_str, ":") do
      # The MODE suffix was discarded here. `:ro` is not decoration — it is the operator
      # saying this container must not write to a media library, a config directory or a
      # socket, and dropping it handed the imported app write access it never had.
      [host, container | mode] ->
        [volume(container, host, nil, opts, read_only_mode?(mode))]

      # A bare container path is an ANONYMOUS volume: Docker owns it, no host side.
      [single] ->
        single = String.trim(single)

        if String.starts_with?(single, "/"),
          do: [volume(single, nil, "volume", opts)],
          else: []

      _ ->
        []
    end
  end

  # Compose's mode field is comma-separated (`ro`, `rw`, `z,ro`, `ro,cached`).
  defp read_only_mode?(mode) do
    mode
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.member?("ro")
  end

  defp volume(container_path, source, type, opts, read_only \\ false) do
    source = source && String.trim(source)
    type = type || infer_type(source)

    %{
      "path" => container_path && String.trim(container_path),
      "type" => type,
      "source" => resolve_source(source, type, opts),
      "description" => nil,
      "read_only" => read_only,
      "optional" => false
    }
  end

  # Compose's own rule: a source that looks like a PATH is a bind, anything else names a
  # volume declared in the top-level `volumes:` block.
  defp infer_type(nil), do: "volume"

  defp infer_type(source) do
    if String.starts_with?(source, ["/", "./", "../", "~/"]) or source in [".", ".."],
      do: "bind",
      else: "volume"
  end

  defp resolve_source(nil, _type, _opts), do: nil

  defp resolve_source(source, "bind", opts) do
    project_dir = Keyword.get(opts, :project_dir)

    cond do
      String.starts_with?(source, "/") ->
        source

      # `~` is the HOST user's home. We are running inside a container, so expanding it
      # here would resolve against the wrong home -- leave it for the operator to fix,
      # where validation will point at it.
      String.starts_with?(source, "~") ->
        source

      is_binary(project_dir) and String.starts_with?(project_dir, "/") ->
        Path.expand(source, project_dir)

      # No project dir: carry the relative path through verbatim. It fails validation and
      # the operator is asked for the absolute path -- which is right. Silently resolving
      # it against some other directory would mount a real folder that holds nothing.
      true ->
        source
    end
  end

  # A named volume created by `docker compose` is prefixed with the project name, whose
  # default is the basename of the project directory. Referencing the bare name would
  # point at a DIFFERENT (and empty) volume than the one the old stack has been writing
  # to, so resolve it the same way compose does.
  defp resolve_source(source, "volume", opts) do
    case Keyword.get(opts, :project_dir) do
      dir when is_binary(dir) and dir != "" ->
        case project_name(dir) do
          "" -> source
          project -> "#{project}_#{source}"
        end

      _ ->
        source
    end
  end

  defp resolve_source(source, _type, _opts), do: source

  defp project_name(project_dir) do
    project_dir
    |> Path.basename()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_-]/, "")
  end

  defp parse_environment(nil), do: []

  defp parse_environment(env) when is_list(env) do
    Enum.flat_map(env, fn
      item when is_binary(item) ->
        case String.split(item, "=", parts: 2) do
          [key, value] -> [%{"key" => String.trim(key), "value" => String.trim(value)}]
          [key] -> [%{"key" => String.trim(key), "value" => ""}]
        end

      _ ->
        []
    end)
  end

  defp parse_environment(env) when is_map(env) do
    Enum.map(env, fn {key, value} ->
      %{"key" => to_string(key), "value" => if(value, do: to_string(value), else: "")}
    end)
  end

  defp parse_environment(_), do: []

  defp parse_depends_on(nil), do: []

  defp parse_depends_on(deps) when is_list(deps) do
    Enum.map(deps, &to_string/1)
  end

  defp parse_depends_on(deps) when is_map(deps) do
    Map.keys(deps) |> Enum.map(&to_string/1)
  end

  defp parse_depends_on(_), do: []

  defp empty_result do
    %{
      ports: [],
      volumes: [],
      env: [],
      depends_on: [],
      network_mode: nil,
      capabilities_add: [],
      capabilities_drop: [],
      devices: [],
      sysctls: %{},
      restart: nil,
      command: nil,
      entrypoint: nil
    }
  end
end
