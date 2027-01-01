defmodule Homelab.Authentik do
  @moduledoc """
  Installs Authentik as HIAB's sign-in provider: the apps of `Homelab.Authentik.Roles`, as a
  `Homelab.CuratedStack`, which `Homelab.Authentik.SetUp` sets up in the same release.
  """

  alias Homelab.Authentik.Roles
  alias Homelab.{CuratedStack, Infrastructure, SignInProvider}
  alias Homelab.Deployments.Release
  alias Homelab.Tenants.Tenant

  @typedoc """
    * `space` - the id of an existing space, or the attributes of one to create
    * `domain` - the address Authentik is opened at, under the base domain
    * `email` - the address of its first administrator
  """
  @type install_opts :: %{space: integer() | map(), domain: String.t(), email: String.t()}

  @doc """
  Installs Authentik. Besides what `Homelab.CuratedStack.install/2` refuses:

    * `:linked` - HIAB has a sign-in provider
    * `:installing` - an Authentik is being installed
    * `:no_dns_token` - HIAB has no Cloudflare token, without which there is no certificate
      and no Traefik
    * `:no_certificates` - HIAB can't get a certificate for its address yet, and nobody can
      sign in there without one
  """
  @spec install(install_opts()) ::
          {:ok, %{space: Tenant.t(), release: Release.t()}} | {:error, term()}
  def install(opts) do
    cond do
      SignInProvider.current() -> {:error, :linked}
      installing() -> {:error, :installing}
      not (Infrastructure.tls_enforced?() or dns_token?()) -> {:error, :no_dns_token}
      not certificates?() -> {:error, :no_certificates}
      true -> CuratedStack.install(Roles, opts)
    end
  end

  defp dns_token?, do: Infrastructure.dns_token_source() != nil

  @doc "Whether HIAB has certificates, or has the address and the DNS to ask for them."
  @spec certificates?() :: boolean()
  def certificates?, do: Infrastructure.tls_enforced?() or Infrastructure.acme_ready?()

  @doc "The release that installs Authentik now, or nil."
  @spec installing() :: Release.t() | nil
  def installing, do: CuratedStack.installing(Roles)

  @doc "Why the last install failed, or nil when there is an Authentik."
  @spec last_failure() :: String.t() | nil
  def last_failure do
    if SignInProvider.current() || CuratedStack.spaces(Roles) != [],
      do: nil,
      else: CuratedStack.last_failure(Roles)
  end
end
