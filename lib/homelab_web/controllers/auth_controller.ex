defmodule HomelabWeb.AuthController do
  use HomelabWeb, :controller

  require Logger

  alias Homelab.Accounts
  alias Homelab.Auth.BreakGlass
  alias Homelab.Auth.OidcDiscovery
  alias Homelab.Settings

  def login(conn, _params) do
    issuer = Settings.get("oidc_issuer")
    client_id = Settings.get("oidc_client_id")

    if is_nil(issuer) or is_nil(client_id) do
      # OIDC isn't configured. Normally this means setup isn't done and /setup
      # handles it — but if setup was (wrongly) marked complete, "/setup" bounces
      # back to "/" and we loop. Break out to break-glass when it's armed.
      if BreakGlass.enabled?() do
        conn
        |> put_flash(
          :error,
          "OIDC is not configured. Use break-glass to sign in and finish setup."
        )
        |> redirect(to: "/auth/break-glass")
      else
        conn
        |> put_flash(:error, "OIDC is not configured. Please complete setup.")
        |> redirect(to: "/setup")
      end
    else
      # An issuer that cannot do the code flow answers the callback with an error and no
      # code, and the callback's redirect to "/" comes straight back here: a loop with no
      # message. So it is treated like an issuer that cannot be reached.
      with {:ok, discovery} <- OidcDiscovery.discover(issuer),
           :ok <- OidcDiscovery.check_code_flow(discovery) do
        state = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        redirect_uri = Phoenix.VerifiedRoutes.unverified_url(conn, "/auth/oidc/callback")

        conn
        |> put_session(:oidc_state, state)
        |> redirect(external: build_authorization_url(discovery, client_id, redirect_uri, state))
      else
        {:error, {:code_flow_unsupported, reason}} ->
          oidc_unavailable(conn, reason)

        {:error, _reason} ->
          # Provider unreachable. Redirecting to "/" would bounce straight back
          # here (RequireAuth -> /auth/oidc -> discovery fails -> "/"), an infinite
          # loop — so fail open to break-glass instead.
          oidc_unavailable(conn, "discovery failed")
      end
    end
  end

  def callback(conn, %{"code" => code, "state" => state}) do
    session_state = get_session(conn, :oidc_state)

    if session_state != state or is_nil(session_state) do
      conn
      |> put_flash(:error, "Invalid state. Please try again.")
      |> redirect(to: "/")
    else
      issuer = Settings.get("oidc_issuer")
      client_id = Settings.get("oidc_client_id")
      client_secret = Settings.get("oidc_client_secret")
      redirect_uri = Phoenix.VerifiedRoutes.unverified_url(conn, "/auth/oidc/callback")

      case OidcDiscovery.discover(issuer) do
        {:ok, discovery} ->
          case exchange_code_for_tokens(
                 discovery.token_endpoint,
                 code,
                 client_id,
                 client_secret,
                 redirect_uri
               ) do
            {:ok, %{"access_token" => access_token}} ->
              case fetch_userinfo(discovery.userinfo_endpoint, access_token) do
                {:ok, userinfo} ->
                  case Accounts.get_or_create_from_oidc(userinfo) do
                    {:ok, user} ->
                      Accounts.update_last_login(user)

                      conn
                      |> delete_session(:oidc_state)
                      |> put_session(:user_id, user.id)
                      |> put_flash(:info, "Signed in successfully.")
                      |> redirect(to: "/")

                    {:error, :not_allowed} ->
                      provisioning_refused(conn)

                    {:error, _changeset} ->
                      conn
                      |> put_flash(:error, "Failed to create or update user.")
                      |> redirect(to: "/")
                  end

                {:error, reason} ->
                  Logger.error("OIDC userinfo fetch failed: #{inspect(reason)}")

                  conn
                  |> put_flash(:error, "Failed to fetch user info.")
                  |> redirect(to: "/")
              end

            {:error, reason} ->
              Logger.error(
                "OIDC token exchange failed: #{inspect(reason)}, redirect_uri=#{redirect_uri}"
              )

              detail = token_error_detail(reason)

              conn
              |> put_flash(:error, "Failed to exchange code for tokens: #{detail}")
              |> redirect(to: "/")
          end

        {:error, reason} ->
          Logger.error("OIDC discovery failed for #{issuer}: #{inspect(reason)}")
          oidc_unavailable(conn, "discovery failed")
      end
    end
  end

  def callback(conn, _params) do
    conn
    |> put_flash(:error, "Missing code or state from OIDC provider.")
    |> redirect(to: "/")
  end

  def logout(conn, _params) do
    conn
    |> configure_session(drop: true)
    |> put_flash(:info, "Signed out successfully.")
    |> redirect(to: "/")
  end

  # The provider authenticated them; this instance will not give them an account
  # (see `Homelab.Accounts.get_or_create_from_oidc/1`).
  #
  # Answered in place with a 403 rather than the flash-and-redirect-to-"/" every other
  # error branch here uses. "/" is RequireAuth-protected, so it would bounce to
  # /auth/oidc, on to the provider, back into this callback, and be refused again —
  # an infinite loop with no way out and no message the user ever gets to read.
  defp provisioning_refused(conn) do
    conn
    |> delete_session(:oidc_state)
    |> put_resp_content_type("text/plain")
    |> send_resp(
      403,
      "Signed in with your identity provider, but this instance is not permitted to " <>
        "create an account for you. An administrator can add your email address (or " <>
        "your whole domain, as @example.com) to the OIDC allowlist in Settings."
    )
  end

  # The OIDC provider is unreachable, or cannot sign anyone in the way this app does. If
  # break-glass is configured, send the operator there (the only non-looping way back
  # in); otherwise there is no way to authenticate, so surface that plainly instead of
  # bouncing forever.
  defp oidc_unavailable(conn, detail) do
    if BreakGlass.enabled?() do
      conn
      |> put_flash(:error, "OIDC provider unavailable (#{detail}). Use break-glass to sign in.")
      |> redirect(to: "/auth/break-glass")
    else
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(
        503,
        "OIDC provider is unavailable (#{detail}) and break-glass is not configured. " <>
          "Set HOMELAB_BREAKGLASS_TOKEN to recover access."
      )
    end
  end

  defp build_authorization_url(discovery, client_id, redirect_uri, state) do
    params =
      URI.encode_query(%{
        "response_type" => "code",
        "client_id" => client_id,
        "redirect_uri" => redirect_uri,
        "scope" => "openid email profile",
        "state" => state
      })

    discovery.authorization_endpoint <> "?" <> params
  end

  defp exchange_code_for_tokens(token_endpoint, code, client_id, client_secret, redirect_uri) do
    body = [
      grant_type: "authorization_code",
      code: code,
      redirect_uri: redirect_uri,
      client_id: client_id,
      client_secret: client_secret || ""
    ]

    Logger.debug(
      "OIDC token exchange: endpoint=#{token_endpoint} redirect_uri=#{redirect_uri} client_id=#{client_id} secret_present?=#{client_secret not in [nil, ""]}"
    )

    case Req.post(token_endpoint, form: body, receive_timeout: 10_000) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        Logger.error("OIDC token endpoint returned #{status}: #{inspect(body)}")
        {:error, {:token_error, status, body}}

      {:error, reason} ->
        Logger.error("OIDC token endpoint connection error: #{inspect(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  defp token_error_detail({:token_error, status, %{"error" => error} = body}) do
    desc = Map.get(body, "error_description", "")
    if desc != "", do: "#{error} - #{desc} (HTTP #{status})", else: "#{error} (HTTP #{status})"
  end

  defp token_error_detail({:token_error, status, body}) when is_binary(body) do
    "HTTP #{status}: #{String.slice(body, 0, 200)}"
  end

  defp token_error_detail({:token_error, status, _body}), do: "HTTP #{status}"
  defp token_error_detail({:connection_error, reason}), do: "connection error: #{inspect(reason)}"
  defp token_error_detail(other), do: inspect(other)

  defp fetch_userinfo(userinfo_endpoint, access_token) do
    case Req.get(userinfo_endpoint,
           headers: [{"authorization", "Bearer #{access_token}"}],
           receive_timeout: 10_000
         ) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end
end
