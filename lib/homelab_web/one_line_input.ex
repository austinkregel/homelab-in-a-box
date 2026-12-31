defmodule HomelabWeb.OneLineInput do
  @moduledoc """
  Reads back a value that is shown in a one-line `<input>`.

  A browser drops the line ends of such an input's value, so a private key with several
  lines comes back on one with every change to its form.
  """

  @doc "What was typed over `current`: `current` itself when only its line ends are gone."
  @spec typed(String.t() | nil, String.t()) :: String.t() | nil
  def typed(current, posted) when is_binary(current) do
    if String.replace(current, ["\r", "\n"], "") == posted, do: current, else: posted
  end

  def typed(_current, posted), do: posted
end
