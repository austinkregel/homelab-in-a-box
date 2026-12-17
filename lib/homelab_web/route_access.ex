defmodule HomelabWeb.RouteAccess do
  @moduledoc """
  Whether a user may open a page, read from the router rather than from a list of paths.

  A browser route that pipes through the router's `:admin` pipeline is refused by
  `HomelabWeb.Plugs.RequireAdmin` to anyone `Homelab.Accounts.admin?/1` does not accept.
  Asking the router which pipelines a path goes through keeps a page's links in step with
  that refusal when a route moves between the member and admin scopes.
  """

  alias Homelab.Accounts
  alias HomelabWeb.Router

  @doc """
  True when `user` may open the page at `path` (a GET), false when the router's admin
  pipeline would refuse them.

  Raises `ArgumentError` when no GET route matches `path`: a link to it would be broken
  for everyone, which is a bug in the caller.
  """
  @spec can_open?(Accounts.User.t() | nil, String.t()) :: boolean()
  def can_open?(user, path) when is_binary(path) do
    case Phoenix.Router.route_info(Router, "GET", path, nil) do
      %{pipe_through: pipelines} -> :admin not in pipelines or Accounts.admin?(user)
      :error -> raise ArgumentError, "no GET route matches #{inspect(path)}"
    end
  end
end
