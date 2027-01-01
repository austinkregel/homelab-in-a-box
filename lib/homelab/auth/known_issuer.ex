defmodule Homelab.Auth.KnownIssuer do
  @moduledoc """
  The discovery document HIAB signs people in with, as long as it is of the issuer HIAB
  knows.

  OpenID Connect Discovery wants a document to name the issuer it is found at. Not every
  provider does: Authentik with one identifier for all its providers names its own root, and
  Entra's `common` a placeholder for the tenant. So HIAB writes down which issuer a document
  names when somebody saves or links it, or at the first sign-in of an install that has
  nothing written down, and refuses one that names another from then on. Who answers there is
  then not who the accounts here came from.

  The setting `oidc_named_issuer` has the `oidc_issuer` it is about beside the name, so it
  says nothing about an `oidc_issuer` that was changed since. For a client at a provider HIAB
  is linked to, the name is with the client, until HIAB signs people in with it.
  """

  alias Homelab.Auth.OidcDiscovery
  alias Homelab.Settings
  alias Homelab.SignInProviders.Http

  @setting "oidc_named_issuer"

  @type problem :: {:another_issuer, String.t()} | {:not_recorded, String.t()} | Http.problem()

  @doc """
  Reads the document of the setting `oidc_issuer`, which `address` is. What it names is
  written down when nothing was.
  """
  @spec discover(String.t()) :: {:ok, OidcDiscovery.t()} | {:error, problem()}
  def discover(address) do
    with {:ok, discovery} <- OidcDiscovery.discover(address),
         :ok <- known(address, discovery.issuer),
         do: {:ok, discovery}
  end

  @doc "Reads the document at `address`, which has to name the issuer `known`."
  @spec discover(String.t(), String.t()) :: {:ok, OidcDiscovery.t()} | {:error, problem()}
  def discover(address, known) do
    with {:ok, discovery} <- OidcDiscovery.discover(address),
         :ok <- same(address, discovery.issuer, known),
         do: {:ok, discovery}
  end

  @doc "What `Homelab.Settings.put_all/1` has to write together with the `oidc_issuer`."
  @spec change(String.t(), String.t()) :: Settings.change()
  def change(address, named), do: {@setting, Jason.encode!([address, named]), category: "auth"}

  @doc "The issuer the document at `address` named when it was written down, or nil."
  @spec named(String.t()) :: String.t() | nil
  def named(address) do
    with json when is_binary(json) <- Settings.get(@setting),
         [about, named] = Jason.decode!(json),
         true <- OidcDiscovery.same_issuer?(about, address) do
      named
    else
      _nothing_about_it -> nil
    end
  end

  defp known(address, named) do
    case named(address) do
      nil -> record(address, named)
      known -> same(address, named, known)
    end
  end

  # Two sign-ins can be the first at once. The one that is refused the write goes by what the
  # other wrote.
  defp record(address, named) do
    with {:error, refused} <- Settings.put_all([change(address, named)]) do
      Settings.evict(@setting)

      if known = named(address),
        do: same(address, named, known),
        else: {:error, {:not_recorded, Settings.describe_refusal(refused)}}
    end
  end

  defp same(address, named, known) do
    if OidcDiscovery.same_issuer?(named, known),
      do: :ok,
      else:
        {:error,
         {:another_issuer,
          "the discovery document at #{address} is for the issuer #{named}, and HIAB knows " <>
            "it as #{known}"}}
  end
end
