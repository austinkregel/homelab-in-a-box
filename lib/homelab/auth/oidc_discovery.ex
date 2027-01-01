defmodule Homelab.Auth.OidcDiscovery do
  @moduledoc """
  Fetches and parses OIDC provider capabilities from the
  `.well-known/openid-configuration` endpoint.
  """

  alias Homelab.SignInProviders.Http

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
  Fetches the OIDC discovery document from the given issuer URL.

  Which issuer the document names is for the caller to judge: some providers name another
  than the one their document is at. `Homelab.Auth.KnownIssuer` does for signing in.
  """
  @spec discover(String.t()) :: {:ok, t()} | {:error, Http.problem()}
  def discover(issuer_url) do
    case Http.request(:get, document_url(issuer_url), explain: &Http.oauth_error/1) do
      {:ok, %{"issuer" => issuer} = body} when is_binary(issuer) ->
        {:ok, parse(body)}

      {:ok, %{}} ->
        {:error, {:unexpected, "the discovery document at #{issuer_url} names no issuer"}}

      {:ok, _other} ->
        {:error, {:unexpected, "what is at #{document_url(issuer_url)} is no discovery document"}}

      {:error, problem} ->
        {:error, problem}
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
    asked = [:authorization_endpoint, :token_endpoint, :userinfo_endpoint]
    missing = Enum.filter(asked, &is_nil(Map.fetch!(discovery, &1)))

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

      missing != [] ->
        {:error,
         {:code_flow_unsupported,
          "The issuer's discovery document has no address HIAB can use as its " <>
            "#{Enum.join(missing, ", ")}, which sign-in asks."}}

      true ->
        :ok
    end
  end

  @doc """
  Discovers `issuer` and checks it can do the authorization code flow, for a save that
  must refuse an issuer sign-in can't use. Returns the issuer its document names, which the
  save records with `Homelab.Auth.KnownIssuer.change/2`. The error is a sentence for the
  operator.
  """
  @spec verify_code_flow(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def verify_code_flow(issuer) do
    with {:ok, discovery} <- discover(issuer),
         :ok <- check_code_flow(discovery) do
      {:ok, discovery.issuer}
    else
      {:error, problem} -> {:error, describe(problem, issuer)}
    end
  end

  @doc "Why sign-in can't use `issuer`, as a sentence for the operator that enters it."
  @spec describe({:code_flow_unsupported, String.t()} | Http.problem(), String.t()) :: String.t()
  def describe({:code_flow_unsupported, reason}, _issuer), do: reason

  def describe({:unreachable, _why}, issuer),
    do: "Could not reach #{issuer}. Is the provider up, and resolvable from this container?"

  def describe({:refused, status, _why} = problem, _issuer) when status in 300..399,
    do: "#{Http.describe(problem, "The provider")} Enter the address where its document is."

  def describe({:refused, status, _why}, issuer) do
    "#{document_url(issuer)} returned HTTP #{status}. Check the issuer is the provider's BASE url."
  end

  def describe(problem, _issuer), do: Http.describe(problem, "The provider")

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

  @doc """
  Reads a decoded discovery document. An address in it that is none is nil, and of a list
  only the texts are kept.
  """
  @spec parse(map()) :: t()
  def parse(body) do
    %__MODULE__{
      issuer: if(is_binary(body["issuer"]), do: body["issuer"]),
      authorization_endpoint: address(body["authorization_endpoint"]),
      token_endpoint: address(body["token_endpoint"]),
      userinfo_endpoint: address(body["userinfo_endpoint"]),
      machine_info_endpoint: address(body["machine_info_endpoint"]),
      jwks_uri: address(body["jwks_uri"]),
      device_authorization_endpoint: address(body["device_authorization_endpoint"]),
      end_session_endpoint: address(body["end_session_endpoint"]),
      grant_types_supported:
        texts(Map.get(body, "grant_types_supported", @default_grant_types)) || [],
      scopes_supported: texts(body["scopes_supported"]) || [],
      response_types_supported: texts(body["response_types_supported"]),
      token_endpoint_auth_methods_supported:
        texts(body["token_endpoint_auth_methods_supported"]) || [],
      raw: body
    }
  end

  defp address(text) when is_binary(text) do
    case URI.new(text) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["https", "http"] and host not in [nil, ""] ->
        text

      _ ->
        nil
    end
  end

  defp address(_other), do: nil

  defp texts(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp texts(_other), do: nil
end
