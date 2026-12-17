defmodule Homelab.Test.FunPlug do
  @moduledoc """
  A plug that hands every request to the one-argument function it is given, for serving a
  test's canned responses from a server the test starts itself:

      start_supervised!({Bandit, plug: {Homelab.Test.FunPlug, fn conn -> ... end}, ...})
  """

  @behaviour Plug

  @impl true
  def init(fun) when is_function(fun, 1), do: fun

  @impl true
  def call(conn, fun), do: fun.(conn)
end
