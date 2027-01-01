defmodule HomelabWeb.AuthController do
  use HomelabWeb, :controller

  require Logger

  alias Homelab.Accounts
  alias Homelab.Audit
  alias Homelab.Auth.BreakGlass
  alias Homelab.Auth.OidcDiscovery
  alias Homelab.Settings
  alias Homelab.SignInProvider
  alias HomelabWeb.Plugs.RequireAuth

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
      case authorize(conn, :oidc_state, issuer, client_id) do
        {:ok, conn} -> conn
        # Redirecting to "/" would bounce straight back here (RequireAuth -> /auth/oidc ->
        # discovery fails -> "/"), an infinite loop — so fail open to break-glass instead.
        {:error, why} -> oidc_unavailable(conn, why)
      end
    end
  end

  @doc """
  Signs somebody in at the provider HIAB is about to sign people in at. `callback/2` moves
  HIAB's sign-in there once that works (`Homelab.SignInProvider.confirm/2`).
  """
  def confirm(conn, _params) do
    provider = SignInProvider.pending()

    cond do
      is_nil(provider) ->
        back(conn, :error, "There is no sign-in provider that waits for a first sign-in.")

      not may_confirm?(conn) ->
        conn
        |> put_flash(:error, "An administrator has to sign in to HIAB first.")
        |> redirect(to: "/")

      true ->
        %{"issuer" => issuer, "client_id" => client_id} = provider["client"]

        case authorize(conn, :oidc_confirm_state, issuer, client_id) do
          {:ok, conn} ->
            conn

          {:error, why} ->
            back(conn, :error, "#{SignInProvider.name(provider)} can't sign you in: #{why}.")
        end
    end
  end

  # During setup nobody can have signed in.
  defp may_confirm?(conn), do: not Settings.setup_completed?() or Accounts.admin?(user(conn))

  defp user(conn) do
    case RequireAuth.current_user(conn) do
      {:ok, user} -> user
      :error -> nil
    end
  end

  # An issuer that cannot do the code flow answers the callback with an error and no code,
  # and the callback's redirect to "/" comes straight back to the login: a loop with no
  # message. So it is treated like an issuer that cannot be reached.
  defp authorize(conn, session_key, issuer, client_id) do
    with {:ok, discovery} <- OidcDiscovery.discover(issuer),
         :ok <- OidcDiscovery.check_code_flow(discovery) do
      state = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      url = build_authorization_url(discovery, client_id, redirect_uri(conn), state)
      {:ok, conn |> put_session(session_key, state) |> redirect(external: url)}
    else
      {:error, {:code_flow_unsupported, reason}} -> {:error, reason}
      {:error, _reason} -> {:error, "discovery failed"}
    end
  end

  defp redirect_uri(conn),
    do: Phoenix.VerifiedRoutes.unverified_url(conn, "/auth/oidc/callback")

  def callback(conn, %{"code" => code, "state" => state}) do
    cond do
      state == get_session(conn, :oidc_state) -> signed_in(conn, code)
      state == get_session(conn, :oidc_confirm_state) -> confirmed(conn, code)
      true -> conn |> put_flash(:error, "Invalid state. Please try again.") |> redirect(to: "/")
    end
  end

  def callback(conn, _params) do
    conn
    |> put_flash(:error, "Missing code or state from OIDC provider.")
    |> redirect(to: "/")
  end

  defp signed_in(conn, code) do
    client = %{
      "issuer" => Settings.get("oidc_issuer"),
      "client_id" => Settings.get("oidc_client_id"),
      "client_secret" => Settings.get("oidc_client_secret")
    }

    with {:ok, userinfo} <- identify(conn, client, code),
         {:ok, user} <- Accounts.get_or_create_from_oidc(userinfo) do
      Accounts.update_last_login(user)

      conn
      |> delete_session(:oidc_state)
      |> put_session(:user_id, user.id)
      |> put_flash(:info, "Signed in successfully.")
      |> redirect(to: "/")
    else
      {:error, :discovery} ->
        oidc_unavailable(conn, "discovery failed")

      {:error, :not_allowed} ->
        provisioning_refused(conn)

      {:error, :email_not_verified} ->
        email_not_verified(conn)

      {:error, %Ecto.Changeset{}} ->
        conn |> put_flash(:error, "Failed to create or update user.") |> redirect(to: "/")

      {:error, message} ->
        conn |> put_flash(:error, message) |> redirect(to: "/")
    end
  end

  # The sign-in has to come back to a provider that still waits for it, and to somebody who
  # may still do it.
  defp confirmed(conn, code) do
    conn = delete_session(conn, :oidc_confirm_state)
    provider = SignInProvider.pending()

    if provider && may_confirm?(conn) do
      name = SignInProvider.name(provider)

      with {:ok, userinfo} <- identify(conn, provider["client"], code),
           {:ok, user} <- SignInProvider.confirm(userinfo, user(conn)) do
        Accounts.update_last_login(user)
        Audit.log("sign_in_provider.confirm", "auth", nil, user_id: user.id)

        conn
        |> configure_session(renew: true)
        |> put_session(:user_id, user.id)
        |> back(:info, "HIAB signs people in at #{name} from now on.")
      else
        {:error, why} -> back(conn, :error, not_confirmed(why, name))
      end
    else
      back(conn, :error, "The provider no longer waits for a first sign-in. Please try again.")
    end
  end

  defp not_confirmed(:discovery, name), do: "#{name} can't be reached."

  defp not_confirmed(:not_admin, name) do
    "HIAB's sign-in did not move: the account you signed in to at #{name} is not an " <>
      "administrator here. Sign in there as somebody who is."
  end

  defp not_confirmed(:unknown_person, name) do
    "HIAB's sign-in did not move: nobody here has the email address you signed in with at " <>
      "#{name}. Sign in to HIAB first."
  end

  defp not_confirmed(%Ecto.Changeset{} = changeset, _name),
    do: "HIAB's sign-in did not move: #{Homelab.ChangesetErrors.to_sentence(changeset)}."

  defp not_confirmed(message, _name), do: message

  # Where the provider is shown: in setup, or in Settings.
  defp back(conn, kind, message) do
    to =
      if Settings.setup_completed?(),
        do: ~p"/settings?section=authentication",
        else: ~p"/setup?step=3"

    conn |> put_flash(kind, message) |> redirect(to: to)
  end

  # Who signed in at the client's issuer.
  defp identify(conn, %{"issuer" => issuer} = client, code) do
    with {:ok, discovery} <- discover(issuer),
         {:ok, %{"access_token" => access_token}} <-
           exchange_code_for_tokens(
             discovery.token_endpoint,
             code,
             client["client_id"],
             client["client_secret"],
             redirect_uri(conn)
           ),
         {:ok, %{"sub" => _} = userinfo} <-
           fetch_userinfo(discovery.userinfo_endpoint, access_token) do
      {:ok, userinfo}
    else
      {:error, reason} when elem(reason, 0) in [:token_error, :connection_error] ->
        Logger.error(
          "OIDC token exchange failed: #{inspect(reason)}, redirect_uri=#{redirect_uri(conn)}"
        )

        {:error, "Failed to exchange code for tokens: #{token_error_detail(reason)}"}

      {:error, {:userinfo, reason}} ->
        Logger.error("OIDC userinfo fetch failed: #{inspect(reason)}")
        {:error, "Failed to fetch user info."}

      {:error, :discovery} ->
        {:error, :discovery}

      {:ok, _without_what_it_should_have} ->
        {:error, "The provider did not say who signed in."}
    end
  end

  defp discover(issuer) do
    with {:error, reason} <- OidcDiscovery.discover(issuer) do
      Logger.error("OIDC discovery failed for #{issuer}: #{inspect(reason)}")
      {:error, :discovery}
    end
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

  # They have an account from before HIAB's sign-in moved to another provider, and anybody
  # could say that address is theirs. Answered in place for the reason above.
  defp email_not_verified(conn) do
    conn
    |> delete_session(:oidc_state)
    |> put_resp_content_type("text/plain")
    |> send_resp(
      403,
      "This instance has an account with your email address, from before its sign-in moved " <>
        "to another provider. The provider does not say that the address is verified, so " <>
        "the account can't be given to you. An administrator can verify it at the " <>
        "provider, and has to turn off that people change their own address there."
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
        {:error, {:userinfo, {:http_error, status}}}

      {:error, reason} ->
        {:error, {:userinfo, {:connection_error, reason}}}
    end
  end
end
