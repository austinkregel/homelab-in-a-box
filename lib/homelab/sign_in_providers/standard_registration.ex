defmodule Homelab.SignInProviders.StandardRegistration do
  @moduledoc """
  A provider that registers clients by the standard: OAuth 2.0 Dynamic Client Registration
  (RFC 7591), and its management protocol (RFC 7592) to change and delete them. Written for
  aut.hair.

  The `access` has `"address"`, and the `"client_id"` and `"client_secret"` of a client
  there with the scope `client-registration`. HIAB asks for a token with it for each
  registration.

  A client comes back with a token of its own, the only thing that can change or delete it.
  The provider chooses the client's id, so when its answer to a registration is lost nobody
  knows which client to delete.
  """

  @behaviour Homelab.Behaviours.SignInProvider

  alias Homelab.Auth.OidcDiscovery
  alias Homelab.SignInProviders.Http

  @scope "client-registration"

  @impl true
  def driver_id, do: "aut_hair"

  @impl true
  def display_name, do: "aut.hair"

  @doc "The port aut.hair listens on."
  def port, do: 8000

  @doc "The address Traefik asks whether a request may pass, at the aut.hair it reaches at `server`."
  @spec forward_auth_address(String.t()) :: String.t()
  def forward_auth_address(server), do: server <> "/outpost.goauthentik.io/auth/nginx"

  @doc """
  Whether the client may register others. aut.hair gives a token the scope without looking
  whether the client has it, so the registration itself is asked, with nothing to register:
  that is refused as invalid by a provider that would otherwise have done it.
  """
  @impl true
  def check(access) do
    with {:ok, discovery} <- discover(access),
         {:ok, endpoint} <- registration_endpoint(discovery),
         {:ok, token} <- token(access, discovery) do
      :post
      |> Http.request(endpoint, auth: {:bearer, token}, json: %{})
      |> may_register(&delete_client(access, client(&1, discovery, [])))
    end
  end

  defp may_register({:error, {:refused, 400, _}}, _delete), do: {:ok, report([])}

  defp may_register({:error, {:refused, status, _}}, _delete) when status in [401, 403],
    do: {:ok, report(["register clients"])}

  defp may_register({:error, problem}, _delete), do: {:error, problem}
  defp may_register({:ok, made}, delete), do: with(:ok <- delete.(made), do: {:ok, report([])})

  # aut.hair says with each sign-in whether that address is verified.
  defp report(missing),
    do: %{version: nil, missing: missing, left_over: [], emails_verified?: true}

  @impl true
  def status(access) do
    with {:ok, discovery} <- discover(access),
         {:ok, _token} <- token(access, discovery),
         do: {:ok, %{version: nil, emails_verified?: true}}
  end

  @impl true
  def create_client(access, spec) do
    with {:ok, discovery} <- discover(access),
         {:ok, endpoint} <- registration_endpoint(discovery),
         {:ok, token} <- token(access, discovery) do
      case Http.request(:post, endpoint, auth: {:bearer, token}, json: metadata(spec)) do
        {:ok, %{"client_id" => _} = made} ->
          {:ok, client(made, discovery, spec.redirect_uris)}

        {:ok, _other} ->
          lost(spec, {:unexpected, "it did not say which client it registered"})

        {:error, problem} ->
          not_registered(spec, problem)
      end
    end
  end

  defp not_registered(spec, problem) do
    if Http.answer_lost?(problem), do: lost(spec, problem), else: {:error, problem}
  end

  defp lost(spec, problem), do: {:error, {:may_be_left_over, spec.name, problem}}

  # An update replaces all of the client's metadata, and has to name the client.
  @impl true
  def change_client(_access, client, spec) do
    body = Map.put(metadata(spec), "client_id", client["client_id"])

    with {:ok, %{} = changed} <-
           Http.request(:put, client["registration_client_uri"],
             auth: own_token(client),
             json: body
           ) do
      {:ok,
       client
       |> Map.merge(Map.take(changed, issued()))
       |> Map.put("redirect_uris", spec.redirect_uris)}
    end
  end

  @impl true
  def delete_client(_access, client) do
    case Http.request(:delete, client["registration_client_uri"], auth: own_token(client)) do
      {:ok, _} -> :ok
      # RFC 7592, section 2: what a provider answers for a client it does not have.
      {:error, {:refused, 401, _}} -> :ok
      {:error, problem} -> {:error, problem}
    end
  end

  defp own_token(client), do: {:bearer, client["registration_access_token"]}

  defp metadata(spec) do
    %{
      "client_name" => spec.name,
      "redirect_uris" => spec.redirect_uris,
      "post_logout_redirect_uris" => spec.post_logout_redirect_uris,
      "grant_types" => ["authorization_code"],
      "response_types" => ["code"],
      "scope" => "openid email profile",
      "token_endpoint_auth_method" => "client_secret_post"
    }
  end

  # What the provider issues; an update may issue it again.
  defp issued, do: ~w(client_secret registration_access_token registration_client_uri)

  defp client(made, discovery, redirect_uris) do
    made
    |> Map.take(issued())
    |> Map.merge(%{
      "client_id" => to_string(made["client_id"]),
      "issuer" => discovery.issuer,
      "redirect_uris" => redirect_uris
    })
  end

  defp discover(%{"address" => address}) do
    url = address <> "/.well-known/openid-configuration"

    case Http.request(:get, url) do
      {:ok, %{"issuer" => _} = document} -> {:ok, OidcDiscovery.parse(document)}
      {:ok, _other} -> {:error, {:unexpected, "#{url} is not a discovery document"}}
      {:error, problem} -> {:error, problem}
    end
  end

  defp registration_endpoint(%OidcDiscovery{raw: %{"registration_endpoint" => endpoint}})
       when is_binary(endpoint),
       do: {:ok, endpoint}

  defp registration_endpoint(_discovery),
    do: {:error, {:unexpected, "its discovery document names no registration_endpoint"}}

  defp token(access, discovery) do
    form = [
      grant_type: "client_credentials",
      client_id: access["client_id"],
      client_secret: access["client_secret"],
      scope: @scope
    ]

    case Http.request(:post, discovery.token_endpoint, form: form) do
      {:ok, %{"access_token" => token}} -> {:ok, token}
      {:ok, _other} -> {:error, {:unexpected, "it gave no token"}}
      {:error, problem} -> {:error, problem}
    end
  end
end
