defmodule Homelab.ComputeAgent do
  @moduledoc """
  Installs compute-agent-server, the control plane that machines running compute-agent
  connect to: the app of `Homelab.ComputeAgent.Roles`, as a `Homelab.CuratedStack`.
  """

  alias Homelab.ComputeAgent.Roles
  alias Homelab.CuratedStack
  alias Homelab.Deployments.Release
  alias Homelab.Tenants.Tenant

  @typedoc """
  `space` is the id of an existing space, or the attributes of one to create. The rest is
  described at `t:Homelab.ComputeAgent.Roles.context/0`.
  """
  @type install_opts :: %{
          space: integer() | map(),
          domain: String.t(),
          oidc_issuer: String.t(),
          oidc_client_id: String.t(),
          oidc_client_secret: String.t(),
          admin_permission: String.t(),
          agent_token: String.t() | nil
        }

  @doc "The spaces that have compute-agent-server."
  @spec spaces() :: [Tenant.t()]
  def spaces, do: CuratedStack.spaces(Roles)

  @doc "Installs it. See `Homelab.CuratedStack.install/2` for when it is refused."
  @spec install(install_opts()) ::
          {:ok, %{space: Tenant.t(), release: Release.t()}} | {:error, term()}
  def install(opts), do: CuratedStack.install(Roles, opts)
end
