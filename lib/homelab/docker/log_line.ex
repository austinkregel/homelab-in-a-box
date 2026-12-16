defmodule Homelab.Docker.LogLine do
  @moduledoc """
  One line of container output, tagged with the stream it came from.

  A TTY container has a single merged stream, so its lines are `:tty`: the daemon
  cannot say whether the process wrote them to stdout or stderr.
  """

  @enforce_keys [:stream, :text]
  defstruct [:stream, :text]

  @type t :: %__MODULE__{stream: :stdout | :stderr | :tty, text: String.t()}
end
