defmodule Homelab.Docker.LogStream do
  @moduledoc """
  Parses the body of the Docker Engine API's `/logs` endpoints into lines.

  Without a TTY the body is a sequence of frames: an 8-byte header (stream type,
  three zero bytes, big-endian payload length) followed by the payload. A frame is
  not a line. It can hold several lines, or part of one, so partial lines are
  buffered per stream until their newline arrives.

  With a TTY the body is the raw terminal output, with no headers. The bytes alone
  do not say which form they are in, so the caller passes the container's TTY flag.
  """

  alias Homelab.Docker.LogLine

  @stdout 1
  @stderr 2
  @system_error 3

  @doc """
  Returns `{:ok, lines}` in the order the lines were completed.

  A body that does not match the framing is an error, never passed through.
  """
  @spec parse(term(), boolean()) :: {:ok, [LogLine.t()]} | {:error, term()}
  def parse(body, true = _tty?) when is_binary(body) do
    {lines, rest} = split_lines(body)
    lines = if rest == "", do: lines, else: lines ++ [rest]

    {:ok, Enum.map(lines, &line(:tty, &1))}
  end

  def parse(body, false = _tty?) when is_binary(body), do: parse_frames(body, 0, %{}, [])

  def parse(body, _tty?), do: {:error, {:unexpected_log_body, body}}

  # `partials` maps a stream to `{frame_index, bytes}` for its unterminated line.
  defp parse_frames(<<>>, _index, partials, acc) do
    unterminated =
      partials
      |> Enum.sort_by(fn {_stream, {started, _bytes}} -> started end)
      |> Enum.map(fn {stream, {_started, bytes}} -> line(stream, bytes) end)

    {:ok, Enum.reverse(acc, unterminated)}
  end

  defp parse_frames(
         <<type, 0, 0, 0, size::32, payload::binary-size(size), rest::binary>>,
         index,
         partials,
         acc
       )
       when type in [@stdout, @stderr] do
    stream = if type == @stdout, do: :stdout, else: :stderr
    {started, pending} = Map.get(partials, stream, {index, ""})
    {lines, remainder} = split_lines(pending <> payload)

    partials =
      cond do
        remainder == "" -> Map.delete(partials, stream)
        lines == [] -> Map.put(partials, stream, {started, remainder})
        true -> Map.put(partials, stream, {index, remainder})
      end

    acc = Enum.reduce(lines, acc, &[line(stream, &1) | &2])

    parse_frames(rest, index + 1, partials, acc)
  end

  # The daemon reports a failure partway through a stream as a frame of its own.
  defp parse_frames(
         <<@system_error, 0, 0, 0, size::32, message::binary-size(size), _rest::binary>>,
         _index,
         _partials,
         _acc
       ),
       do: {:error, {:daemon_log_error, String.replace_invalid(message)}}

  defp parse_frames(rest, index, _partials, _acc),
    do: {:error, {:malformed_log_stream, %{frame: index, remaining_bytes: byte_size(rest)}}}

  # Splits into the newline-terminated lines and whatever follows the last newline.
  defp split_lines(bytes) do
    {lines, [rest]} = bytes |> :binary.split("\n", [:global]) |> Enum.split(-1)
    {lines, rest}
  end

  # Invalid UTF-8 is replaced only once the line is whole, so a character split
  # across two frames survives. LiveView cannot send invalid UTF-8 to the browser.
  defp line(stream, bytes) do
    text = bytes |> String.replace_suffix("\r", "") |> String.replace_invalid()
    %LogLine{stream: stream, text: text}
  end
end
