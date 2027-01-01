defmodule Homelab.Auth.OidcDiscovery do
  @moduledoc """
  Fetches and parses OIDC provider capabilities from the
  `.well-known/openid-configuration` endpoint.
  """

  defstruct [
    :issuer,
    :authorization_endpoint,
    :token_endpoint,
    :userinfo_endpoint,
    :machine_info_endpoint,
    :jwks_uri,
    :device_authorization_endpoint,
    :end_session_endpoint,
    :response_types_supported,
    grant_types_supported: [],
    scopes_supported: [],
    token_endpoint_auth_methods_supported: [],
    raw: %{}
  ]

  @type t :: %__MODULE__{}

  # OpenID Connect Discovery 1.0, section 3: `grant_types_supported` is OPTIONAL, and "If
  # omitted, the default value is ["authorization_code", "implicit"]".
  # `response_types_supported` is REQUIRED and has no default, so an absent one stays nil.
  @default_grant_types ["authorization_code", "implicit"]

  @doc """
  Fetches the OIDC discovery document from the given issuer URL. One that names another
  issuer is refused with `{:error, {:another_issuer, sentence}}`, as OpenID Connect Discovery
  1.0, section 4.3, requires.
  """
  @spec discover(String.t()) :: {:ok, t()} | {:error, term()}
  def discover(issuer_url) do
    case Req.get(document_url(issuer_url), retry: false, receive_timeout: 10_000) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        discovery = parse(body)
        with :ok <- check_issuer(discovery, issuer_url), do: {:ok, discovery}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  @doc "Where the issuer has its discovery document."
  @spec document_url(String.t()) :: String.t()
  def document_url(issuer_url),
    do: String.trim_trailing(issuer_url, "/") <> "/.well-known/openid-configuration"

  @doc "Whether the document is the one of `issuer`."
  @spec check_issuer(t(), String.t()) :: :ok | {:error, {:another_issuer, String.t()}}
  def check_issuer(%__MODULE__{issuer: named}, issuer) do
    if same_issuer?(named, issuer) do
      :ok
    else
      said = if is_binary(named), do: "is for the issuer #{named}", else: "names no issuer"
      {:error, {:another_issuer, "the discovery document at #{issuer} #{said}"}}
    end
  end

  @doc """
  Whether two issuers are one. A slash at the end makes no difference, for both have their
  discovery document at the same address, and people leave it out.
  """
  @spec same_issuer?(term(), term()) :: boolean()
  def same_issuer?(one, other) when is_binary(one) and is_binary(other),
    do: String.trim_trailing(one, "/") == String.trim_trailing(other, "/")

  def same_issuer?(_one, _other), do: false

  @doc "Whether `url` has the scheme, host and port of `address`."
  @spec same_origin?(term(), String.t()) :: boolean()
  def same_origin?(url, address) when is_binary(url) do
    origin = fn text ->
      with {:ok, %URI{scheme: scheme, host: host, port: port}} when is_binary(host) <-
             URI.new(text),
           do: {scheme, String.downcase(host), port}
    end

    match?({_scheme, _host, _port}, origin.(url)) and origin.(url) == origin.(address)
  end

  def same_origin?(_url, _address), do: false

  @doc """
  Checks whether the discovery document advertises the given grant type.
  """
  def supports_grant?(%__MODULE__{grant_types_supported: grants}, grant_type) do
    grant_type in grants
  end

  def supports_authorization_code?(discovery) do
    supports_grant?(discovery, "authorization_code")
  end

  @doc """
  Whether the issuer can sign a user in the way HIAB does it: the authorization code
  flow, which sends `response_type=code` and then redeems the code with the
  `authorization_code` grant.

  Returns `{:error, {:code_flow_unsupported, reason}}`, with a sentence saying which
  field rules it out, when the document says the issuer cannot.
  """
  @spec check_code_flow(t()) :: :ok | {:error, {:code_flow_unsupported, String.t()}}
  def check_code_flow(%__MODULE__{} = discovery) do
    cond do
      not supports_authorization_code?(discovery) ->
        {:error,
         {:code_flow_unsupported,
          "The issuer's grant_types_supported (#{listed(discovery.grant_types_supported)}) " <>
            "does not include authorization_code, the grant sign-in uses."}}

      is_nil(discovery.response_types_supported) ->
        {:error,
         {:code_flow_unsupported,
          "The issuer's discovery document has no response_types_supported, which OpenID " <>
            "Connect Discovery requires, so it does not say whether the issuer supports the " <>
            "code response type sign-in uses."}}

      "code" not in discovery.response_types_supported ->
        {:error,
         {:code_flow_unsupported,
          "The issuer's response_types_supported " <>
            "(#{listed(discovery.response_types_supported)}) does not include code, the " <>
            "response type sign-in uses."}}

      true ->
        :ok
    end
  end

  @doc """
  Discovers `issuer` and checks it can do the authorization code flow, for a save that
  must refuse an issuer sign-in can't use. The error is a sentence for the operator.
  """
  @spec verify_code_flow(String.t()) :: :ok | {:error, String.t()}
  def verify_code_flow(issuer) do
    with {:ok, discovery} <- discover(issuer),
         :ok <- check_code_flow(discovery) do
      :ok
    else
      {:error, {:code_flow_unsupported, reason}} ->
        {:error, reason}

      {:error, {:another_issuer, why}} ->
        {:error, "HIAB can't use this issuer: #{why}. Enter the one the provider has."}

      {:error, {:http_error, status}} ->
        {:error,
         "#{issuer}/.well-known/openid-configuration returned HTTP #{status}. " <>
           "Check the issuer is the provider's BASE url."}

      {:error, {:connection_error, _reason}} ->
        {:error,
         "Could not reach #{issuer}. Is the provider up, and resolvable from this container?"}
    end
  end

  defp listed([]), do: "empty"
  defp listed(values), do: Enum.join(values, ", ")

  def supports_device_flow?(discovery) do
    supports_grant?(discovery, "urn:ietf:params:oauth:grant-type:device_code") ||
      discovery.device_authorization_endpoint != nil
  end

  def supports_refresh?(discovery) do
    supports_grant?(discovery, "refresh_token")
  end

  @doc """
  Whether the issuer can identify a `client_credentials` token.

  `machine_info_endpoint` is not in the OIDC spec — it is the broker's, since `userinfo`
  has no answer for a token with no user behind it.
  """
  def supports_machine_info?(%__MODULE__{} = discovery) do
    discovery.machine_info_endpoint != nil and supports_grant?(discovery, "client_credentials")
  end

  @doc """
  Serializes a discovery struct to a JSON-encodable map for storage.
  """
  def to_json(%__MODULE__{} = d) do
    Jason.encode!(Map.from_struct(d) |> Map.delete(:raw))
  end

  @doc """
  Deserializes a stored JSON string back into a discovery struct.
  """
  def from_json(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, map} -> {:ok, parse(map)}
      error -> error
    end
  end

  @doc "Reads a decoded discovery document."
  @spec parse(map()) :: t()
  def parse(body) do
    %__MODULE__{
      issuer: body["issuer"],
      authorization_endpoint: body["authorization_endpoint"],
      token_endpoint: body["token_endpoint"],
      userinfo_endpoint: body["userinfo_endpoint"],
      machine_info_endpoint: body["machine_info_endpoint"],
      jwks_uri: body["jwks_uri"],
      device_authorization_endpoint: body["device_authorization_endpoint"],
      end_session_endpoint: body["end_session_endpoint"],
      grant_types_supported: Map.get(body, "grant_types_supported", @default_grant_types) || [],
      scopes_supported: body["scopes_supported"] || [],
      response_types_supported: body["response_types_supported"],
      token_endpoint_auth_methods_supported: body["token_endpoint_auth_methods_supported"] || [],
      raw: body
    }
  end
end
