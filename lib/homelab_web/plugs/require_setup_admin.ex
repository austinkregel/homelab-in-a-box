defmodule HomelabWeb.Plugs.RequireSetupAdmin do
  @moduledoc """
  Restricts the setup wizard to whom `Homelab.Accounts.may_set_up?/1` lets set HIAB up:
  anybody while it has no administrator, and then an administrator.

  The refusal is a page of its own, for there is no other to send people to while setup is
  unfinished: every path leads back here.

  Also gives the browser session an id, as `setup_browser`. Before there is an administrator
  it is all that tells who started an install of a sign-in provider, and only they are shown
  its first password.
  """
  import Phoenix.Controller
  import Plug.Conn

  alias Homelab.{Accounts, Settings}
  alias Homelab.Auth.BreakGlass
  alias HomelabWeb.Plugs.RequireAuth
  alias HomelabWeb.SetupLockedHTML

  def init(opts), do: opts

  def call(conn, _opts) do
    user =
      case RequireAuth.current_user(conn) do
        {:ok, user} -> user
        :error -> nil
      end

    if Accounts.may_set_up?(user), do: with_browser_id(conn), else: refuse(conn, user)
  end

  defp with_browser_id(conn) do
    if get_session(conn, "setup_browser"),
      do: conn,
      else: put_session(conn, "setup_browser", Base.encode64(:crypto.strong_rand_bytes(32)))
  end

  defp refuse(conn, user) do
    conn
    |> put_status(:forbidden)
    |> put_layout(false)
    |> put_view(html: SetupLockedHTML)
    |> render(:page,
      page_title: "Setup",
      user: user,
      sign_in?: Settings.get("oidc_issuer") not in [nil, ""],
      break_glass?: BreakGlass.enabled?()
    )
    |> halt()
  end
end
