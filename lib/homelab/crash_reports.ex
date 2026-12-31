defmodule Homelab.CrashReports do
  @moduledoc """
  Keeps the values a process was working with out of what is reported when it crashes.

  A crash report prints the process's state, its last message, the arguments of the call
  that failed and the term that did not match. In HIAB those can hold the environment of a
  deployment: a page's assigns, the form it was sent, a container's spec. `scrub/1` keeps
  the outline of such a term, with the names of its keys, and hides its strings:

      iex> Homelab.CrashReports.scrub({:ok, %{env: %{"DB_PASSWORD" => "hunter2"}, port: 80}})
      {:ok, %{env: %{"DB_PASSWORD" => "[hidden]"}, port: 80}}

  The text of an `{:error, text}` is kept, because it says what went wrong, and so is the
  message of an exception.

  It is applied to the three places where a crash leaves HIAB: the log (`install/0`), the
  traces (`cover_telemetry/1`) and the error recorded on a release's step.
  """

  @hidden "[hidden]"

  # The fields of an exception that hold the term it is about.
  @exception_terms [:term, :value, :args, :original, :reason, :stack, :left, :right]

  @servers [{:gen_server, :terminate}, {:gen_event, :terminate}, {:gen_statem, :terminate}]

  @crashes [
    {:proc_lib, :crash},
    {Task.Supervisor, :terminating},
    {:supervisor, :start_error},
    {:supervisor, :child_terminated},
    {:supervisor, :shutdown},
    {:supervisor, :shutdown_error}
  ]

  @doc "Scrubs every crash that is logged from here on."
  @spec install() :: :ok
  def install do
    :ok = Logger.add_translator({__MODULE__, :translate})

    case :logger.add_primary_filter(__MODULE__, {&__MODULE__.filter/2, []}) do
      :ok -> :ok
      {:error, {:already_exist, _}} -> :ok
    end
  end

  @doc false
  # A Logger translator: the default one, given the scrubbed report.
  def translate(min_level, level, :report, {label, report}) when label in @crashes,
    do: Logger.Translator.translate(min_level, level, :report, {label, scrub(report)})

  # A server's report is a map with its label inside.
  def translate(min_level, level, :report, {:logger, %{label: label} = report})
      when label in @servers,
      do: Logger.Translator.translate(min_level, level, :report, {:logger, scrub(report)})

  # A process that no OTP behaviour runs is reported as a format and its arguments.
  def translate(min_level, :error, :format, {format, args}),
    do: Logger.Translator.translate(min_level, :error, :format, {format, scrub(args)})

  def translate(_min_level, _level, _kind, _data), do: :none

  @doc false
  # The web server logs a failed request as finished text, with the exception and the
  # connection in the metadata.
  def filter(
        %{meta: %{domain: [:elixir, :bandit], crash_reason: {reason, stack}} = meta} = event,
        _
      ) do
    {reason, stack} = scrub({reason, stack})
    kind = if is_exception(reason), do: :error, else: :exit
    meta = %{Map.new(meta, &scrub_metadata/1) | crash_reason: {reason, stack}}

    %{event | msg: {:string, Exception.format(kind, reason, stack)}, meta: meta}
  end

  def filter(_event, _extra), do: :ignore

  defp scrub_metadata({key, value}) when key in [:conn, :plug, :websock], do: {key, scrub(value)}
  defp scrub_metadata(other), do: other

  @doc """
  Hands the telemetry handler `id` its events with the reason and stacktrace of an
  exception scrubbed. `event` is one of the events it is attached to.
  """
  @spec cover_telemetry(term(), :telemetry.event_name()) :: :ok
  def cover_telemetry(id, event) do
    handlers = Enum.filter(:telemetry.list_handlers([]), &(&1.id == id))
    %{function: function, config: config} = Enum.find(handlers, &(&1.event_name == event))
    events = Enum.map(handlers, & &1.event_name)

    :ok = :telemetry.detach(id)
    :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, {function, config})
  end

  @doc false
  def handle_event(event, measurements, metadata, {function, config}) do
    covered = Map.take(metadata, [:reason, :exception, :stacktrace])
    function.(event, measurements, Map.merge(metadata, scrub_each(covered)), config)
  end

  defp scrub_each(map), do: Map.new(map, fn {key, value} -> {key, scrub(value)} end)

  @doc "`term` without the strings it holds."
  @spec scrub(term()) :: term()
  def scrub(text) when is_binary(text), do: @hidden

  def scrub(%Ecto.InvalidChangesetError{changeset: changeset} = error) do
    changeset = %{
      changeset
      | changes: scrub(changeset.changes),
        params: scrub(changeset.params),
        data: struct(changeset.data.__struct__)
    }

    %{error | changeset: changeset}
  end

  def scrub(%{__exception__: true} = exception) do
    exception
    |> Map.take(@exception_terms)
    |> scrub_each()
    |> then(&Map.merge(exception, &1))
  end

  # The name of the event is what tells one message of a page from another.
  def scrub(%Phoenix.Socket.Message{event: event, payload: payload}),
    do: %{struct: Phoenix.Socket.Message, event: event, payload: scrub_payload(payload)}

  def scrub(%module{}), do: %{struct: module}
  def scrub(%{} = map), do: scrub_each(map)

  def scrub({:error, text}) when is_binary(text), do: {:error, text}

  def scrub(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&scrub/1) |> List.to_tuple()

  def scrub([head | tail]), do: [scrub(head) | scrub(tail)]
  def scrub(other), do: other

  defp scrub_payload(%{"event" => event} = payload) when is_binary(event),
    do: %{scrub(payload) | "event" => event}

  defp scrub_payload(payload), do: scrub(payload)
end
