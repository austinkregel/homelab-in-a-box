defmodule Homelab.Auth.OidcDiscoveryCodeFlowTest do
  @moduledoc """
  Whether a discovery document allows the authorization code flow, read the way OpenID
  Connect Discovery 1.0 section 3 defines the two fields that decide it.
  """
  use ExUnit.Case, async: true

  alias Homelab.Auth.OidcDiscovery

  @base %{
    "issuer" => "https://auth.example.com",
    "authorization_endpoint" => "https://auth.example.com/authorize",
    "token_endpoint" => "https://auth.example.com/token",
    "userinfo_endpoint" => "https://auth.example.com/userinfo",
    "jwks_uri" => "https://auth.example.com/jwks",
    "grant_types_supported" => ["authorization_code", "refresh_token"],
    "response_types_supported" => ["code", "id_token"]
  }

  defp discovery(doc) do
    {:ok, discovery} = doc |> Jason.encode!() |> OidcDiscovery.from_json()
    discovery
  end

  test "a document listing the code grant and the code response type allows it" do
    assert OidcDiscovery.check_code_flow(discovery(@base)) == :ok
  end

  test "an omitted grant_types_supported means the spec's default, which includes the code grant" do
    doc = Map.delete(@base, "grant_types_supported")

    assert discovery(doc).grant_types_supported == ["authorization_code", "implicit"]
    assert OidcDiscovery.supports_authorization_code?(discovery(doc))
    assert OidcDiscovery.check_code_flow(discovery(doc)) == :ok
  end

  test "a grant list without authorization_code rules it out, and says so" do
    doc = Map.put(@base, "grant_types_supported", ["client_credentials"])

    assert {:error, {:code_flow_unsupported, reason}} =
             OidcDiscovery.check_code_flow(discovery(doc))

    assert reason =~ "grant_types_supported (client_credentials)"
    assert reason =~ "authorization_code"
  end

  test "an empty grant list rules it out" do
    doc = Map.put(@base, "grant_types_supported", [])

    assert {:error, {:code_flow_unsupported, reason}} =
             OidcDiscovery.check_code_flow(discovery(doc))

    assert reason =~ "grant_types_supported (empty)"
  end

  test "a response type list without code rules it out, and says so" do
    doc = Map.put(@base, "response_types_supported", ["id_token", "id_token token"])

    assert {:error, {:code_flow_unsupported, reason}} =
             OidcDiscovery.check_code_flow(discovery(doc))

    assert reason =~ "response_types_supported (id_token, id_token token)"
    assert reason =~ "code"
  end

  test "an omitted response_types_supported, which the spec requires, is a failure" do
    doc = Map.delete(@base, "response_types_supported")

    assert discovery(doc).response_types_supported == nil

    assert {:error, {:code_flow_unsupported, reason}} =
             OidcDiscovery.check_code_flow(discovery(doc))

    assert reason =~ "no response_types_supported"
  end
end
