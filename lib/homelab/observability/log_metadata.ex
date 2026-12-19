defmodule Homelab.Observability.LogMetadata do
  @moduledoc """
  A `:logger` filter for the OTLP log handler that makes every metadata value readable.

  The OpenTelemetry log handler exports each metadata key as a log attribute, converting
  the value as it stands. Erlang terms come out unreadable that way: a file name is a
  charlist, so it arrives as an array of integers; `mfa` and `domain` arrive as JSON
  arrays. This filter rewrites the event's metadata before that handler sees it:

    * `mfa` becomes `"Module.function/arity"`.
    * `domain` becomes its parts joined with dots, e.g. `"elixir"` or `"otp.sasl"`.
    * `crash_reason` becomes the formatted exception or exit with its stacktrace.
    * A printable charlist becomes a string.
    * Strings, numbers, booleans and atoms are kept as they are.
    * Anything else (pids, references, tuples, maps) becomes its `inspect/1` text.

  `time`, `gl`, `report_cb` and `otel_scope` are left alone: the handler reads `time` as
  the observed time, calls `report_cb` to format a report and reads `otel_scope` as a
  record, and exports none of `time`, `gl` and `report_cb` as attributes. The filter is
  attached to the OTLP handler only, so stdout logging is unchanged.
  """

  @kept_as_is [:time, :gl, :report_cb, :otel_scope]

  @doc false
  def filter(%{meta: meta} = event, _extra) do
    %{event | meta: Map.new(meta, fn {key, value} -> {key, clean(key, value)} end)}
  end

  @doc "The readable form of metadata `value` under `key`."
  def clean(key, value) when key in @kept_as_is, do: value

  def clean(:mfa, {module, function, arity}) when is_atom(module) and is_atom(function),
    do: Exception.format_mfa(module, function, arity)

  def clean(:domain, domain) when is_list(domain) do
    if Enum.all?(domain, &is_atom/1),
      do: Enum.map_join(domain, ".", &Atom.to_string/1),
      else: inspect(domain)
  end

  def clean(:crash_reason, {%{__exception__: true} = exception, stacktrace})
      when is_list(stacktrace),
      do: Exception.format(:error, exception, stacktrace)

  def clean(:crash_reason, {reason, stacktrace}) when is_list(stacktrace),
    do: Exception.format(:exit, reason, stacktrace)

  def clean(_key, value)
      when is_binary(value) or is_number(value) or is_boolean(value) or is_atom(value),
      do: value

  def clean(_key, value) when is_list(value) do
    if value != [] and :io_lib.printable_unicode_list(value),
      do: List.to_string(value),
      else: inspect(value)
  end

  def clean(_key, value), do: inspect(value)
end
