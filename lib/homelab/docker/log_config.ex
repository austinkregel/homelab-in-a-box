defmodule Homelab.Docker.LogConfig do
  @moduledoc """
  How a container's log is written while an observability stack collects it: every line
  has to say which app it comes from.

  Docker's `json-file` driver copies the labels it is told to onto every line, and it is
  the one whose files a log collector can read. Without a stack, a container keeps the
  daemon's own default.
  """

  alias Homelab.Docker.Client

  # What the daemon keeps by default under its `local` driver. `json-file` keeps
  # everything unless told otherwise.
  @rotation %{"max-size" => "20m", "max-file" => "5"}

  @doc """
  Adds `:log_config` to `spec`: the driver and its options for a spec with `:log_labels`,
  or nil for the daemon's default.

  The daemon fills in its own options for a container on its default driver, so the
  rotation an operator configured there stands. Where the default is another driver those
  options do not apply, and the log is given a limit here.
  """
  @spec put(map()) :: {:ok, map()} | {:error, term()}
  def put(%{log_labels: [_ | _] = labels} = spec),
    do: put(spec, %{"labels" => Enum.join(labels, ",")})

  def put(spec), do: {:ok, Map.put(spec, :log_config, nil)}

  defp put(spec, options) do
    case Client.get("/info") do
      {:ok, %{"LoggingDriver" => "json-file"}} -> {:ok, with_options(spec, options)}
      {:ok, %{"LoggingDriver" => _}} -> {:ok, with_options(spec, Map.merge(@rotation, options))}
      {:ok, _info} -> {:error, :logging_driver_unknown}
      {:error, reason} -> {:error, {:logging_driver_unknown, reason}}
    end
  end

  defp with_options(spec, options),
    do: Map.put(spec, :log_config, %{driver: "json-file", options: options})
end
