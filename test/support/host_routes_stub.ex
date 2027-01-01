defmodule Homelab.Docker.HostRoutesStub do
  @moduledoc """
  Stands in for `Homelab.Docker.HostRoutes` in tests, which have no host to ask. It has no
  routes unless the test, which must be `async: false`, says otherwise with `stage/1`.
  """

  alias Homelab.Docker.HostRoutes

  def read, do: Application.get_env(:homelab, :host_routes_answer, fn -> {:ok, []} end).()

  @doc """
  Has the host answer with the routes `output` lists, as `ip route` prints them, or with
  what `output` returns when it is a function.
  """
  def stage(output) when is_binary(output), do: stage(fn -> HostRoutes.parse(output) end)

  def stage(answer) when is_function(answer, 0) do
    Application.put_env(:homelab, :host_routes_answer, answer)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:homelab, :host_routes_answer) end)
  end
end
