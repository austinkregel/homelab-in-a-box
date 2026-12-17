defmodule HomelabWeb.BreakGlassController do
  @moduledoc """
  Emergency, non-OIDC admin login (see `Homelab.Auth.BreakGlass`).

  When break-glass is not configured the routes 404 — the feature is invisible.
  When it is configured, `GET /auth/break-glass` renders a standalone token form
  and `POST` verifies it, logging a loud audit entry either way.

  The page (`HomelabWeb.BreakGlassHTML.page/1`) is a whole document of its own,
  sent without the app's layouts, on purpose: break-glass must work even when the
  rest of the app's assigns/session state can't be assumed.
  """
  use HomelabWeb, :controller

  require Logger

  alias Homelab.Accounts
  alias Homelab.Audit
  alias Homelab.Auth.BreakGlass
  alias HomelabWeb.BreakGlassHTML
  alias Phoenix.HTML.Safe

  plug :ensure_enabled

  def new(conn, _params), do: render_form(conn, nil)

  def create(conn, %{"token" => token}) when is_binary(token) do
    if BreakGlass.verify(token) do
      grant(conn)
    else
      deny(conn)
    end
  end

  def create(conn, _params), do: deny(conn)

  # --- internals ------------------------------------------------------------

  defp grant(conn) do
    case Accounts.get_or_create_breakglass_admin(BreakGlass.user_label()) do
      {:ok, user} ->
        Accounts.update_last_login(user)

        Audit.log("break_glass.login", "auth", nil,
          user_id: user.id,
          metadata: %{"ip" => client_ip(conn)}
        )

        Logger.warning("BREAK-GLASS login SUCCEEDED from #{client_ip(conn)} (user_id=#{user.id})")

        # One-time: burn the token now so it can never be reused. The session is
        # already being established, so even if the file removal fails the login
        # still completes (consume/0 logs loudly in that case).
        BreakGlass.consume()

        conn
        # Renew the session id on privilege grant, then attach the identity.
        |> configure_session(renew: true)
        |> put_session(:user_id, user.id)
        |> put_flash(:info, "Signed in via break-glass. Restore OIDC and rotate the token.")
        |> redirect(to: "/")

      {:error, _changeset} ->
        Logger.error("BREAK-GLASS: admin user could not be created")
        render_form(conn, "Break-glass admin could not be created. Check logs.")
    end
  end

  defp deny(conn) do
    Audit.log("break_glass.denied", "auth", nil, metadata: %{"ip" => client_ip(conn)})
    Logger.warning("BREAK-GLASS login DENIED from #{client_ip(conn)}")
    # Crude constant-cost throttle: a high-entropy token isn't feasibly
    # brute-forceable, but this removes any incentive to try in a tight loop.
    # Configurable so tests don't pay the second.
    Process.sleep(Application.get_env(:homelab, :breakglass_deny_delay_ms, 1_000))
    render_form(conn, "Invalid break-glass token.")
  end

  defp ensure_enabled(conn, _opts) do
    if BreakGlass.enabled?() do
      conn
    else
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(404, "Not found")
      |> halt()
    end
  end

  defp client_ip(conn) do
    case conn.remote_ip do
      ip when is_tuple(ip) -> ip |> :inet.ntoa() |> to_string()
      _ -> "unknown"
    end
  end

  defp render_form(conn, error) do
    page =
      %{csrf_token: Plug.CSRFProtection.get_csrf_token(), error: error}
      |> BreakGlassHTML.page()
      |> Safe.to_iodata()

    conn |> put_resp_content_type("text/html") |> send_resp(status_for(error), page)
  end

  defp status_for(nil), do: 200
  defp status_for(_error), do: 401
end
