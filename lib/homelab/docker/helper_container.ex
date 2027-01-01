defmodule Homelab.Docker.HelperContainer do
  @moduledoc """
  A short-lived container that does work where the data is.

  HIAB runs in a container of its own and sees none of the host's folders or volumes,
  but the daemon can mount any of them. A helper is created with the mounts a job needs,
  runs a script against them as root, and is removed.

  A container that is not running can still be read from and written to through the
  archive endpoints, mounts included, so a helper only runs while it has a script to run.

  The image is `:migrate_helper_image` (default `alpine:3.20`), pulled when the daemon
  does not have it. `create/3` labels every helper `homelab.helper` and not
  `homelab.managed`, so the reconciler never sees one.
  """

  alias Homelab.Backups.Instance.Database
  alias Homelab.Docker.{Client, ReqClient}

  require Logger

  @default_image "alpine:3.20"

  # Copying, counting or clearing a large volume takes as long as the disk needs.
  @wait_timeout 6 * 60 * 60 * 1000

  @step_path "hiab-step.sh"

  @doc "The image helpers run."
  def image, do: Application.get_env(:homelab, :migrate_helper_image, @default_image)

  @doc "Pulls the helper image unless the daemon has it."
  def ensure_image(image \\ image()) do
    case Client.get("/images/#{image}/json") do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> pull(image)
      {:error, reason} -> {:error, {:image_inspect_failed, reason}}
    end
  end

  defp pull(image) do
    {name, tag} = ReqClient.split_image_ref(image)
    Logger.info("[helper_container] pulling helper image #{image}")

    case Client.post_stream("/images/create?fromImage=#{name}&tag=#{tag}") do
      :ok -> :ok
      {:error, reason} -> {:error, {:image_pull_failed, reason}}
    end
  end

  @doc """
  Creates a helper for `run/2`, with `mounts` in the Engine API's form. It has no network
  unless `network` names one. `purpose` is the value of its label. With `labels/2` in its
  place the helper also says which HIAB made it, for `remove_left/1`.
  """
  @spec create([map()], String.t() | labels(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def create(mounts, purpose_or_labels, network \\ "none")

  def create(mounts, purpose, network) when is_binary(purpose),
    do: create(mounts, %{"homelab.helper" => purpose}, network)

  def create(mounts, %{} = labels, network) do
    with :ok <- ensure_image() do
      create_from(%{
        "Image" => image(),
        "Cmd" => ["/bin/sh", "/" <> @step_path],
        "Tty" => true,
        "Labels" => labels,
        "HostConfig" => %{
          "Mounts" => mounts,
          "NetworkMode" => network,
          # `run/2` reads its output back through the daemon, which not every log driver
          # the host may default to can do.
          "LogConfig" => %{"Type" => "json-file", "Config" => %{}}
        }
      })
    end
  end

  @type labels :: %{String.t() => String.t()}

  @doc """
  The labels of a helper made for `purpose` by the HIAB whose database is at `connection`:
  another HIAB can use the same daemon, with a database of its own.
  """
  @spec labels(String.t(), Database.connection()) :: labels()
  def labels(purpose, %{host: host, port: port, database: database} \\ Database.connection()) do
    %{
      "homelab.helper" => purpose,
      "homelab.helper.database" => "#{host}:#{port}/#{database}"
    }
  end

  @doc """
  Removes the helpers this HIAB made for `purpose` with `labels/2` that are still there,
  running or not.
  """
  @spec remove_left(String.t()) :: :ok | {:error, term()}
  def remove_left(purpose) do
    with {:ok, left} <- list_left(purpose),
         do: left |> Enum.map(&remove(&1["Id"])) |> Enum.find(:ok, &(&1 != :ok))
  end

  @doc """
  The id of a helper as `remove_left/1` finds them that does not run, for `run/2`, or nil.
  """
  @spec idle(String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def idle(purpose) do
    with {:ok, left} <- list_left(purpose),
         do: {:ok, Enum.find_value(left, &(&1["State"] in ["created", "exited"] && &1["Id"]))}
  end

  defp list_left(purpose) do
    labels = for {name, value} <- labels(purpose), do: "#{name}=#{value}"
    filters = Jason.encode!(%{"label" => labels})
    Client.get("/containers/json?all=true&filters=#{URI.encode_www_form(filters)}")
  end

  @doc "Creates a container from the Engine API `body` and returns its id."
  def create_from(body) do
    case Client.post("/containers/create", body) do
      {:ok, %{"Id" => id}} -> {:ok, id}
      {:error, reason} -> {:error, {:create_failed, reason}}
    end
  end

  @doc """
  Runs `script` in a helper made by `create/2` and returns what it printed, or
  `{:error, {:helper_failed, status, output}}` when it exits with anything but 0. The same
  helper can run one script after another.
  """
  @spec run(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def run(id, script) do
    # The log holds every script this helper has run, so each one marks where it starts.
    marker = "hiab-step-#{System.unique_integer([:positive])}"

    # A script the last caller left running, because HIAB died while it ran, would go on
    # working under this one, and would be read from a file that is being replaced.
    with {:ok, _} <- Client.post("/containers/#{id}/stop?t=0"),
         :ok <- put_files(id, [{@step_path, "echo #{marker}\n" <> script}]),
         :ok <- start(id),
         {:ok, status} <- wait(id),
         {:ok, log} <- logs(id) do
      output =
        log |> String.split(marker <> "\r\n") |> List.last() |> String.replace("\r\n", "\n")

      if status == 0, do: {:ok, output}, else: {:error, {:helper_failed, status, tail(output)}}
    end
  end

  @doc "Writes small files, given as `{path relative to /, contents}`, into a helper."
  def put_files(id, files) do
    with {:ok, tar} <- tar(files), do: Client.upload_archive(id, "/", tar)
  end

  defp tar(files) do
    path = Path.join(System.tmp_dir!(), "hiab-files-#{System.unique_integer([:positive])}.tar")
    entries = for {name, contents} <- files, do: {String.to_charlist(name), contents}

    try do
      with :ok <- :erl_tar.create(String.to_charlist(path), entries), do: File.read(path)
    after
      File.rm(path)
    end
  end

  def start(id) do
    case Client.post("/containers/#{id}/start") do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:start_failed, reason}}
    end
  end

  @doc "Waits for the container to exit, and returns its exit status."
  def wait(id) do
    case Client.post("/containers/#{id}/wait", nil, receive_timeout: @wait_timeout) do
      {:ok, %{"StatusCode" => code}} -> {:ok, code}
      {:error, reason} -> {:error, {:wait_failed, reason}}
    end
  end

  def logs(id) do
    case Client.get("/containers/#{id}/logs?stdout=true&stderr=true") do
      {:ok, body} when is_binary(body) -> {:ok, body}
      {:ok, other} -> {:error, {:logs_failed, {:unexpected_body, other}}}
      {:error, reason} -> {:error, {:logs_failed, reason}}
    end
  end

  @doc "The end of a helper's output, for an error."
  def tail(log), do: String.slice(log, -2000, 2000) || log

  @doc """
  Removes a helper, running or not, and the volumes the daemon made for it. A volume it was
  given by name stays. One that is already gone is removed.
  """
  def remove(id) do
    case Client.delete("/containers/#{id}?force=true&v=true") do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> :ok
      {:error, reason} -> {:error, {:helper_not_removed, id, reason}}
    end
  end
end
