defmodule Homelab.Test.FakeAutHair do
  @moduledoc """
  The client registration of aut.hair, in memory, with the answers its source gives:
  `AuthenticateInitialAccessToken` and `DynamicClientRegistrationController`.

  A token carries whatever scope is asked for, and only the registration looks whether the
  client has it. A client that is gone, and a token that isn't its own, get the same 401.

  `start/1` sends HIAB's requests to sign-in providers to it until the test ends, except
  those to a server of the test itself on `localhost`.
  """

  alias Homelab.Test.PassOn

  @address "https://aut.example.com"

  @doc "`:scopes` are those of the client HIAB signs in to it with."
  def start(opts \\ []) do
    {:ok, fake} =
      ExUnit.Callbacks.start_supervised(
        {Agent,
         fn ->
           %{
             scopes: Keyword.get(opts, :scopes, ["client-registration"]),
             answers: Keyword.get(opts, :answers, %{}),
             clients: %{},
             next: 1,
             requests: []
           }
         end},
        id: make_ref()
      )

    previous = Application.get_env(:homelab, :sign_in_provider_req_options)
    Application.put_env(:homelab, :sign_in_provider_req_options, plug: &answer(&1, fake))

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, :sign_in_provider_req_options, previous),
        else: Application.delete_env(:homelab, :sign_in_provider_req_options)
    end)

    fake
  end

  def access(address \\ @address),
    do: %{"address" => address, "client_id" => "7", "client_secret" => "secret"}

  @doc """
  Answers requests to `{method, path}` with `outcome`: `{status, body}`, a transport error,
  or `:lost` for one that is carried out before its answer is lost.
  """
  def fail(fake, method, path, outcome),
    do: Agent.update(fake, &put_in(&1.answers[{method, path}], outcome))

  def heal(fake), do: Agent.update(fake, &%{&1 | answers: %{}})

  def clients(fake), do: Agent.get(fake, & &1.clients)
  def requests(fake), do: fake |> Agent.get(& &1.requests) |> Enum.reverse()

  defp answer(%{host: "localhost"} = conn, _fake), do: PassOn.answer(conn)

  defp answer(conn, fake) do
    request = {conn.method, conn.request_path}

    outcome =
      Agent.get_and_update(fake, fn state ->
        {state.answers[request], %{state | requests: [request | state.requests]}}
      end)

    case outcome do
      nil ->
        respond(conn, carry_out(conn, fake))

      :lost ->
        carry_out(conn, fake)
        Req.Test.transport_error(conn, :timeout)

      {status, body} ->
        respond(conn, {status, body})

      reason ->
        Req.Test.transport_error(conn, reason)
    end
  end

  defp respond(conn, {204, _}), do: Plug.Conn.send_resp(conn, 204, "")

  defp respond(conn, {status, body}) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  defp carry_out(conn, fake) do
    body = Req.Test.raw_body(conn)
    bearer = conn |> Plug.Conn.get_req_header("authorization") |> List.first()

    Agent.get_and_update(fake, fn state ->
      handle(conn.method, conn.request_path, body, bearer, "https://#{conn.host}", state)
    end)
  end

  defp handle("GET", "/.well-known/openid-configuration", _body, _bearer, address, state) do
    {{200,
      %{
        "issuer" => address,
        "authorization_endpoint" => address <> "/oauth/authorize",
        "token_endpoint" => address <> "/oauth/token",
        "userinfo_endpoint" => address <> "/api/oauth/userinfo",
        "registration_endpoint" => address <> "/api/oauth/register",
        "response_types_supported" => ["code"],
        "grant_types_supported" => ["authorization_code", "client_credentials"]
      }}, state}
  end

  defp handle("POST", "/oauth/token", body, _bearer, _address, state) do
    case URI.decode_query(body) do
      %{"client_id" => "7", "client_secret" => "secret", "scope" => "client-registration"} ->
        {{200, %{"access_token" => "initial", "token_type" => "Bearer"}}, state}

      _other ->
        {{401,
          %{"error" => "invalid_client", "error_description" => "Client authentication failed"}},
         state}
    end
  end

  defp handle("POST", "/api/oauth/register", body, "Bearer initial", address, state) do
    metadata = Jason.decode!(body)

    cond do
      "client-registration" not in state.scopes ->
        {{403,
          %{
            "error" => "insufficient_scope",
            "error_description" =>
              "The client holding this token was not given the \"client-registration\" scope."
          }}, state}

      error = invalid(metadata) ->
        {{400, error}, state}

      true ->
        id = to_string(state.next)

        client =
          Map.merge(metadata, %{
            "client_id" => id,
            "client_secret" => "client-secret-#{id}",
            "registration_access_token" => "registration-token-#{id}",
            "registration_client_uri" => "#{address}/api/oauth/register/#{id}"
          })

        {{201, client}, %{put_in(state.clients[id], client) | next: state.next + 1}}
    end
  end

  defp handle(method, "/api/oauth/register/" <> id, body, "Bearer " <> token, _address, state) do
    case {method, state.clients[id]} do
      {"DELETE", %{"registration_access_token" => ^token}} ->
        {{204, nil}, update_in(state.clients, &Map.delete(&1, id))}

      {"PUT", %{"registration_access_token" => ^token} = client} ->
        metadata = Jason.decode!(body)

        cond do
          metadata["client_id"] != id ->
            {{400,
              metadata_error("client_id is required and must match the client being updated.")},
             state}

          error = invalid(metadata) ->
            {{400, error}, state}

          true ->
            # An update answers with the client, without the secret it was given before.
            client = Map.merge(client, metadata)
            {{200, Map.delete(client, "client_secret")}, put_in(state.clients[id], client)}
        end

      _unknown ->
        {{401,
          %{
            "error" => "invalid_token",
            "error_description" => "The registration access token is not valid for this client."
          }}, state}
    end
  end

  defp invalid(%{"client_name" => _, "redirect_uris" => [_ | _] = uris}) do
    if Enum.any?(uris, &(not String.starts_with?(&1, ["https://", "http://localhost"]))),
      do: %{"error" => "invalid_redirect_uri", "error_description" => "https only."}
  end

  defp invalid(_metadata), do: metadata_error("The client name field is required.")

  defp metadata_error(text),
    do: %{"error" => "invalid_client_metadata", "error_description" => text}
end
