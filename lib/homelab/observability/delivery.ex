defmodule Homelab.Observability.Delivery do
  @moduledoc """
  What reaches the observability stack: HIAB's own signals, as its exporters recorded
  them, and what the stack collects from the apps, read from the daemon and the stack.

  The stack publishes no ports, so it can be asked only while HIAB is on its network.
  """

  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Docker.Client
  alias Homelab.{Observability, SelfContainer}
  alias Homelab.Observability.{Exporter, Stack, StackRoles, Stacks}

  # How far back the newest log line and sample are looked for.
  @window "1h"

  @typedoc """
    * `url` - where the signal is sent, or nil when it is not
    * the rest - see `t:Homelab.Observability.Exporter.delivery/0`
  """
  @type signal :: %{
          url: String.t() | nil,
          status: :ok | :failing | nil,
          last_sent_at: DateTime.t() | nil,
          failing_since: DateTime.t() | nil
        }

  @typedoc "When the newest one arrived, nil for none in the last hour, or why it is unknown."
  @type newest :: {:ok, DateTime.t() | nil} | {:error, String.t()}

  @doc "How each of HIAB's signals is doing at the endpoint it has been sent to since HIAB started."
  @spec signals() :: %{traces: signal(), metrics: signal(), logs: signal()}
  def signals do
    Map.new(Observability.current(), fn
      {signal, nil} ->
        {signal, %{url: nil, status: nil, last_sent_at: nil, failing_since: nil}}

      {signal, url} ->
        {signal, Map.put(Exporter.delivery(signal, url), :url, url)}
    end)
  end

  @doc """
  How many of the apps running on this host write the log lines the stack collects, out of
  how many. An app deployed before the stack was installed does not until it is deployed
  again.
  """
  @spec log_coverage() ::
          {:ok, %{running: non_neg_integer(), collected: non_neg_integer()}} | {:error, term()}
  def log_coverage do
    filters =
      URI.encode_www_form(
        Jason.encode!(%{"label" => ["homelab.deployment_id"], "status" => ["running"]})
      )

    with {:ok, containers} <- Client.get("/containers/json?filters=#{filters}"),
         {:ok, apps} <- inspect_all(containers) do
      by_app = Enum.group_by(apps, &elem(&1, 0), &elem(&1, 1))
      collected = Enum.count(by_app, fn {_app, labelled} -> Enum.all?(labelled) end)
      {:ok, %{running: map_size(by_app), collected: collected}}
    end
  end

  # `{deployment id, whether its log lines say whose they are}` for each container. One
  # removed since it was listed is not running.
  defp inspect_all(containers) do
    Enum.reduce_while(containers, {:ok, []}, fn %{"Id" => id}, {:ok, apps} ->
      case Client.get("/containers/#{id}/json") do
        {:ok, container} -> {:cont, {:ok, [app(container) | apps]}}
        {:error, {:not_found, _}} -> {:cont, {:ok, apps}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp app(container) do
    log = get_in(container, ["HostConfig", "LogConfig"]) || %{}
    written = String.split(get_in(log, ["Config", "labels"]) || "", ",")

    {get_in(container, ["Config", "Labels", "homelab.deployment_id"]),
     log["Type"] == "json-file" and StackRoles.log_labels() -- written == []}
  end

  @doc "Whether HIAB can ask the stack: `:ok`, or why it cannot, as a sentence."
  @spec on_network(Stack.t()) :: :ok | {:error, String.t()}
  def on_network(%Stack{} = stack) do
    case SelfContainer.on?(SpecBuilder.tenant_network(stack.tenant)) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        {:error, "HIAB is not on the stack's network"}

      {:error, reason} ->
        {:error, "Docker did not say which networks HIAB is on: #{inspect(reason)}"}
    end
  end

  @doc "When the newest log line of any app was written, as VictoriaLogs has it."
  @spec newest_log_line(Stack.t()) :: newest()
  def newest_log_line(%Stack{} = stack) do
    query = ~s[_time:#{@window} "attrs.homelab.app":* | stats max(_time) as newest]

    with {:ok, body} <- ask(stack, :logs, "/select/logsql/query", query: query) do
      case Jason.decode(body) do
        {:ok, %{"newest" => at}} when at not in [nil, ""] -> parse_time(at)
        {:ok, %{}} -> {:ok, nil}
        {:error, _} when body == "" -> {:ok, nil}
        {:error, _} -> {:error, "VictoriaLogs answered something that is not a result"}
      end
    end
  end

  defp parse_time(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> {:ok, time}
      {:error, _} -> {:error, "VictoriaLogs answered with the time #{inspect(at)}"}
    end
  end

  @doc "When the newest measurement of any container was taken, as VictoriaMetrics has it."
  @spec newest_container_sample(Stack.t()) :: newest()
  def newest_container_sample(%Stack{} = stack) do
    query = "max(tlast_over_time(container_memory_working_set_bytes[#{@window}]))"

    with {:ok, body} <- ask(stack, :metrics, "/api/v1/query", query: query) do
      case Jason.decode(body) do
        {:ok, %{"data" => %{"result" => [%{"value" => [_, seconds]}]}}} ->
          {value, _} = Float.parse(seconds)
          {:ok, DateTime.from_unix!(trunc(value))}

        {:ok, %{"data" => %{"result" => []}}} ->
          {:ok, nil}

        _ ->
          {:error, "VictoriaMetrics answered something that is not a result"}
      end
    end
  end

  @doc """
  Why the app that stores `signal` does not take it, by asking whether it is healthy: a
  sentence, or nil when it answers that it is.
  """
  @spec unreachable(Stack.t(), atom()) :: String.t() | nil
  def unreachable(%Stack{} = stack, signal) do
    {role, _path} = StackRoles.ingest(signal)

    case ask(stack, role, "/health", []) do
      {:ok, _} -> nil
      {:error, reason} -> reason
    end
  end

  defp ask(stack, role, path, params) do
    name = StackRoles.template(role).name

    case Stacks.hosts(stack)[role] do
      nil ->
        {:error, "#{name} was deleted"}

      host ->
        [
          url: "http://#{host}:#{StackRoles.port(role)}#{path}",
          params: params,
          decode_body: false,
          retry: false,
          connect_options: [timeout: 2_000],
          receive_timeout: 5_000
        ]
        |> Keyword.merge(Application.get_env(:homelab, __MODULE__, []))
        |> Req.get()
        |> answer(name)
    end
  end

  defp answer({:ok, %{status: 200, body: body}}, _name), do: {:ok, body}
  defp answer({:ok, %{status: status}}, name), do: {:error, "#{name} answered #{status}"}

  defp answer({:error, reason}, name),
    do: {:error, "#{name} does not answer: #{Exception.message(reason)}"}
end
