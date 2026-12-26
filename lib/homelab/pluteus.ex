defmodule Homelab.Pluteus do
  @moduledoc """
  Installs Pluteus, a household media library: the four apps of `Homelab.Pluteus.Roles`, as
  a `Homelab.CuratedStack`.
  """

  alias Homelab.CuratedStack
  alias Homelab.Deployments.Release
  alias Homelab.Pluteus.Roles
  alias Homelab.Tenants.Tenant

  @typedoc """
  `space` is the id of an existing space, or the attributes of one to create. The rest is
  described at `t:Homelab.Pluteus.Roles.context/0`.
  """
  @type install_opts :: %{
          space: integer() | map(),
          domain: String.t(),
          oidc_issuer: String.t(),
          oidc_client_id: String.t(),
          oidc_client_secret: String.t(),
          folders: [map()]
        }

  @doc "The spaces that have Pluteus."
  @spec spaces() :: [Tenant.t()]
  def spaces, do: CuratedStack.spaces(Roles)

  @doc "Installs Pluteus. See `Homelab.CuratedStack.install/2` for when it is refused."
  @spec install(install_opts()) ::
          {:ok, %{space: Tenant.t(), release: Release.t()}} | {:error, term()}
  def install(opts), do: CuratedStack.install(Roles, opts)
end
