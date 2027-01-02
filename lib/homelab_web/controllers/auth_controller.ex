defmodule HomelabWeb.AuthController do
  use HomelabWeb, :controller

  require Logger

  alias Homelab.Accounts
  alias Homelab.Audit
  alias Homelab.Auth.BreakGlass
  alias Homelab.Auth.KnownIssuer
  alias Homelab.Auth.OidcDiscovery
  alias Homelab.Settings
  alias Homelab.SignInProvider
  alias Homelab.SignInProviders.Http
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
      case discover(issuer) do
        {:ok, discovery} -> authorize(conn, :oidc_state, discovery, client_id)
        # Redirecting to "/" would bounce straight back here (RequireAuth -> /auth/oidc ->
        # discovery fails -> "/"), an infinite loop — so fail open to break-glass instead.
        {:error, {:discovery, problem}} -> oidc_unavailable(conn, problem)
      end
    end
  end

  @doc """
  Signs somebody in at the provider HIAB is about to sign people in at. `callback/2` moves
  HIAB's sign-in there once that works (`Homelab.SignInProvider.confirm/3`).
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
        client = provider["client"]

        case discover(client["issuer"], SignInProvider.named_issuer(client)) do
          {:ok, discovery} ->
            authorize(conn, :oidc_confirm_state, discovery, client["client_id"])

          {:error, problem} ->
            back(conn, :error, not_confirmed(problem, SignInProvider.name(provider)))
        end
    end
  end

  # While HIAB is set up for the first time nobody can have signed in.
  defp may_confirm?(conn) do
    user = user(conn)
    Accounts.admin?(user) or (not Settings.setup_completed?() and Accounts.may_set_up?(user))
  end

  defp user(conn) do
    case RequireAuth.current_user(conn) do
      {:ok, user} -> user
      :error -> nil
    end
  end

  defp authorize(conn, flow, discovery, client_id) do
    state = random()
    verifier = random()
    url = build_authorization_url(discovery, client_id, redirect_uri(conn), state, verifier)

    conn
    |> put_session(flow, state)
    |> put_session(verifier_key(flow), verifier)
    |> redirect(external: url)
  end

  # A sign-in to HIAB and the one that confirms a provider can be under way at once.
  defp verifier_key(:oidc_state), do: :oidc_verifier
  defp verifier_key(:oidc_confirm_state), do: :oidc_confirm_verifier

  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp redirect_uri(conn),
    do: Phoenix.VerifiedRoutes.unverified_url(conn, "/auth/oidc/callback")

  def callback(conn, params) do
    state = params["state"]
    code = params["code"]

    flow =
      state && Enum.find([:oidc_state, :oidc_confirm_state], &(get_session(conn, &1) == state))

    verifier = flow && get_session(conn, verifier_key(flow))

    # However it goes on from here, the state was used.
    conn = if flow, do: forget(conn, flow), else: conn

    cond do
      is_nil(state) or is_nil(code) -> not_returned(conn, flow)
      flow == :oidc_state -> signed_in(conn, code, verifier)
      flow == :oidc_confirm_state -> confirmed(conn, code, verifier)
      true -> conn |> put_flash(:error, "Invalid state. Please try again.") |> redirect(to: "/")
    end
  end

  defp forget(conn, flow),
    do: conn |> delete_session(flow) |> delete_session(verifier_key(flow))

  defp not_returned(conn, :oidc_confirm_state),
    do: back(conn, :error, "The provider did not sign you in. Please try again.")

  defp not_returned(conn, _flow) do
    conn
    |> put_flash(:error, "Missing code or state from OIDC provider.")
    |> redirect(to: "/")
  end

  defp signed_in(conn, code, verifier) do
    client = %{
      "client_id" => Settings.get("oidc_client_id"),
      "client_secret" => Settings.get("oidc_client_secret")
    }

    with {:ok, discovery} <- discover(Settings.get("oidc_issuer")),
         {:ok, userinfo} <- identify(conn, discovery, client, code, verifier),
         {:ok, user} <- Accounts.get_or_create_from_oidc(userinfo) do
      Accounts.update_last_login(user)

      conn
      |> put_session(:user_id, user.id)
      |> put_flash(:info, "Signed in successfully.")
      |> redirect(to: "/")
    else
      {:error, {:discovery, problem}} -> oidc_unavailable(conn, problem)
      {:error, {:exchange, code, said}} -> not_exchanged(conn, code, said)
      {:error, reason} when is_atom(reason) -> no_account(conn, reason)
      {:error, %Ecto.Changeset{} = changeset} -> failed(conn, not_saved(changeset))
      {:error, message} -> failed(conn, message)
    end
  end

  defp not_saved(changeset),
    do: "Failed to create or update user. #{Homelab.ChangesetErrors.to_sentence(changeset)}."

  defp failed(conn, message), do: conn |> put_flash(:error, message) |> redirect(to: "/")

  # Somebody may have given HIAB's client another secret at the provider HIAB is linked to.
  # With the one it has now they can sign in, so they are sent there again.
  defp not_exchanged(conn, "invalid_client", said) do
    before = Settings.get("oidc_client_secret")

    if SignInProvider.active?(SignInProvider.current()) do
      with {:error, reason} <- SignInProvider.refresh(),
           do: Logger.error("The client's secret could not be read: #{inspect(reason)}")
    end

    if Settings.get("oidc_client_secret") == before,
      do: failed(conn, said),
      else: redirect(conn, to: "/auth/oidc")
  end

  defp not_exchanged(conn, _code, said), do: failed(conn, said)

  # The sign-in has to come back to a provider that still waits for it, and to somebody who
  # may still do it.
  defp confirmed(conn, code, verifier) do
    provider = SignInProvider.pending()

    if provider && may_confirm?(conn) do
      name = SignInProvider.name(provider)
      client = provider["client"]

      with {:ok, discovery} <- discover(client["issuer"], SignInProvider.named_issuer(client)),
           {:ok, userinfo} <- identify(conn, discovery, client, code, verifier),
           {:ok, user} <- SignInProvider.confirm(userinfo, user(conn), client) do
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
      back(conn, :error, not_confirmed(:not_pending, nil))
    end
  end

  defp not_confirmed(:not_pending, _name),
    do: "The provider no longer waits for a first sign-in. Please try again."

  defp not_confirmed({:discovery, {:another_issuer, _} = problem}, name) do
    "#{name} can't sign you in: #{undiscovered(problem)}. If it was changed on purpose, " <>
      "unlink it and link it again."
  end

  defp not_confirmed({:discovery, problem}, name),
    do: "#{name} can't sign you in: #{undiscovered(problem)}."

  defp not_confirmed({:exchange, _code, said}, _name), do: said
  defp not_confirmed(message, _name) when is_binary(message), do: message

  defp not_confirmed(%Ecto.Changeset{} = changeset, _name),
    do: "HIAB's sign-in did not move: #{Homelab.ChangesetErrors.to_sentence(changeset)}."

  defp not_confirmed(reason, name), do: "HIAB's sign-in did not move: #{refusal(reason, name)}"

  defp refusal(:not_admin, name) do
    "the account you signed in to at #{name} is not an administrator here. Sign in there as " <>
      "somebody who is."
  end

  defp refusal(:another_account, name) do
    "at #{name} you signed in as somebody else who has an account here. Sign in there as the " <>
      "person you are signed in to HIAB as."
  end

  defp refusal(:unknown_person, _name), do: "you are not signed in to HIAB."

  defp refusal(:not_allowed, _name),
    do: "the email address you signed in with is not in HIAB's setting oidc_allowed_emails."

  defp refusal(:several_accounts, _name),
    do: "several accounts here have your email address, in capitals or not."

  defp refusal(:reserved_sub, name),
    do: "#{name} calls you by an ID that HIAB keeps for its own accounts."

  # Where the provider is shown: in setup, or in Settings.
  defp back(conn, kind, message) do
    to =
      if Settings.setup_completed?(),
        do: ~p"/settings?section=authentication",
        else: ~p"/setup?step=3"

    conn |> put_flash(kind, message) |> redirect(to: to)
  end

  # Who signed in at the provider of the discovery document.
  defp identify(conn, discovery, client, code, verifier) do
    endpoint = discovery.token_endpoint

    with {:ok, %{"access_token" => access_token}} when is_binary(access_token) <-
           exchange_code_for_tokens(endpoint, code, client, redirect_uri(conn), verifier),
         {:ok, %{"sub" => _} = userinfo} <-
           fetch_userinfo(discovery.userinfo_endpoint, access_token) do
      {:ok, userinfo}
    else
      {:error, {:token, problem}} ->
        Logger.error(
          "OIDC token exchange failed: #{inspect(problem)}, redirect_uri=#{redirect_uri(conn)}"
        )

        {code, detail} = failure(problem)
        {:error, {:exchange, code, "Failed to exchange code for tokens: #{detail}"}}

      {:error, {:userinfo, problem}} ->
        Logger.error("OIDC userinfo fetch failed: #{inspect(problem)}")
        {_code, detail} = failure(problem)
        {:error, "Failed to fetch user info: #{detail}"}

      {:ok, _without_what_it_should_have} ->
        {:error, "The provider did not say who signed in."}
    end
  end

  defp discover(issuer), do: issuer |> KnownIssuer.discover() |> usable(issuer)
  defp discover(issuer, known), do: issuer |> KnownIssuer.discover(known) |> usable(issuer)

  # An issuer that cannot do the code flow answers the callback with an error and no code,
  # and the callback's redirect to "/" comes straight back to the login: a loop with no
  # message. So it is treated like an issuer that cannot be reached.
  defp usable(read, issuer) do
    with {:ok, discovery} <- read,
         :ok <- OidcDiscovery.check_code_flow(discovery),
         :ok <- at_home(discovery, issuer) do
      {:ok, discovery}
    else
      {:error, problem} ->
        Logger.error("OIDC discovery failed for #{issuer}: #{inspect(problem)}")
        {:error, {:discovery, problem}}
    end
  end

  # HIAB sends a secret there. A provider it is linked to has everything on its own origin;
  # one whose issuer was entered by hand need not, as Google has not.
  defp at_home(discovery, issuer) do
    linked? = match?(%{"client" => %{"issuer" => ^issuer}}, SignInProvider.current())

    asked = [
      discovery.authorization_endpoint,
      discovery.token_endpoint,
      discovery.userinfo_endpoint
    ]

    if not linked? or Enum.all?(asked, &OidcDiscovery.same_origin?(&1, issuer)),
      do: :ok,
      else: {:error, :elsewhere}
  end

  # The problem, to go on a sentence with.
  defp undiscovered({kind, why}) when kind in [:another_issuer, :not_recorded], do: unended(why)
  defp undiscovered({:code_flow_unsupported, why}), do: unended(why)
  defp undiscovered(:elsewhere), do: "its discovery document sends HIAB to another address"
  defp undiscovered(problem), do: problem |> Http.describe("the provider") |> unended()

  defp unended(sentence), do: String.trim_trailing(sentence, ".")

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
  defp no_account(conn, reason) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(403, why_no_account(reason))
  end

  defp why_no_account(:not_allowed) do
    "Signed in with your identity provider, but this instance is not permitted to " <>
      "create an account for you. An administrator can add your email address (or " <>
      "your whole domain, as @example.com) to the OIDC allowlist in Settings."
  end

  # They have an account from before HIAB's sign-in moved to another provider, and anybody
  # could say that address is theirs.
  defp why_no_account(:email_not_verified) do
    "This instance has an account with your email address, from before its sign-in moved " <>
      "to another provider. The provider does not say that the address is verified, so " <>
      "the account can't be given to you. An administrator can verify it at the " <>
      "provider, and has to turn off that people change their own address there."
  end

  defp why_no_account(:several_accounts) do
    "This instance has several accounts with your email address, from before its sign-in " <>
      "moved to another provider. They differ in capitals only, and none is written as " <>
      "the provider writes it. An administrator can write it there like the one that is yours."
  end

  defp why_no_account(:reserved_sub) do
    "Your identity provider calls you by an ID that this instance keeps for accounts of its " <>
      "own, so you can't sign in with it."
  end

  # The OIDC provider is unreachable, or cannot sign anyone in the way this app does. If
  # break-glass is armed, send the operator there (the only non-looping way back
  # in); otherwise there is no way to authenticate, so surface that plainly instead of
  # bouncing forever.
  defp oidc_unavailable(conn, problem) do
    detail = undiscovered(problem)
    then = once_signed_in(problem)

    if BreakGlass.enabled?() do
      said = "OIDC provider unavailable (#{detail}). Use break-glass to sign in.#{then}"
      conn |> put_flash(:error, said) |> redirect(to: "/auth/break-glass")
    else
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(503, """
      The OIDC provider is unavailable (#{detail}), and break-glass is not armed.

      To get in, run this on the host, and sign in at /auth/break-glass with what it prints:

          #{BreakGlass.arm_command()}
      #{then}
      """)
    end
  end

  defp once_signed_in({:another_issuer, _why}) do
    what =
      if SignInProvider.active?(SignInProvider.current()),
        do: "unlink the provider and link it again",
        else: "press Test discovery and then Use this issuer"

    " If the provider was changed on purpose, #{what} in Settings, under Authentication."
  end

  defp once_signed_in({:refused, status, _why}) when status in 300..399 do
    " Enter the address its discovery document is at as the issuer, in Settings, under " <>
      "Authentication."
  end

  defp once_signed_in(_problem), do: ""

  # With PKCE (RFC 7636): a code is worth nothing outside the browser session it was asked in.
  defp build_authorization_url(discovery, client_id, redirect_uri, state, verifier) do
    params =
      URI.encode_query(%{
        "response_type" => "code",
        "client_id" => client_id,
        "redirect_uri" => redirect_uri,
        "scope" => "openid email profile",
        "state" => state,
        "code_challenge_method" => "S256",
        "code_challenge" => Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
      })

    discovery.authorization_endpoint <> "?" <> params
  end

  defp exchange_code_for_tokens(token_endpoint, code, client, redirect_uri, verifier) do
    %{"client_id" => client_id, "client_secret" => client_secret} = client

    body = [
      grant_type: "authorization_code",
      code: code,
      redirect_uri: redirect_uri,
      client_id: client_id,
      client_secret: client_secret || ""
    ]

    # A sign-in that began before HIAB was updated has none.
    body = if verifier, do: body ++ [code_verifier: verifier], else: body

    Logger.debug(
      "OIDC token exchange: endpoint=#{token_endpoint} redirect_uri=#{redirect_uri} client_id=#{client_id} secret_present?=#{client_secret not in [nil, ""]}"
    )

    # What else a refusal says is for the log only.
    explain = fn body ->
      Logger.error("OIDC token endpoint said: #{inspect(body)}")
      Http.oauth_error(body)
    end

    with {:error, problem} <-
           Http.request(:post, token_endpoint, form: body, explain: explain),
         do: {:error, {:token, problem}}
  end

  defp fetch_userinfo(userinfo_endpoint, access_token) do
    auth = {:bearer, access_token}

    with {:error, problem} <-
           Http.request(:get, userinfo_endpoint, auth: auth, explain: &Http.oauth_error/1),
         do: {:error, {:userinfo, problem}}
  end

  # The OAuth error code, or another reason, and a sentence for the page.
  defp failure({:refused, status, ""}), do: {nil, "HTTP #{status}"}
  defp failure({:refused, status, why}), do: {why, "#{why} (HTTP #{status})"}
  defp failure({:unreachable, _why}), do: {nil, "the provider did not answer"}
  defp failure({:unexpected, why}), do: {nil, why}
end
