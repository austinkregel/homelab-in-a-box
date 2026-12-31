defmodule Homelab.Stalwart do
  @moduledoc """
  The mail, calendar and contacts server HIAB installs, for the network it is on and no
  further: the app of `Homelab.Stalwart.Roles`, as a `Homelab.CuratedStack`.
  """

  import Ecto.Query

  alias Homelab.CuratedStack
  alias Homelab.Deployments.Release
  alias Homelab.Repo
  alias Homelab.Stalwart.{Roles, Server}
  alias Homelab.Tenants.Tenant

  @typedoc """
  `space` is the id of an existing space, or the attributes of one to create. The rest is
  described at `t:Homelab.Stalwart.Roles.context/0`.
  """
  @type install_opts :: %{
          space: integer() | map(),
          host: String.t(),
          domain: String.t(),
          inbox: String.t()
        }

  @doc "The mail server, with its app and the app's space, or nil."
  @spec server() :: Server.t() | nil
  def server, do: Repo.one(from s in Server, preload: [deployment: [:tenant, :app_template]])

  @doc "The mail server that is the deployment `deployment_id`."
  @spec server!(integer()) :: Server.t()
  def server!(deployment_id), do: Repo.get_by!(Server, deployment_id: deployment_id)

  @doc "Installs it. See `Homelab.CuratedStack.install/2` for when it is refused."
  @spec install(install_opts()) ::
          {:ok, %{space: Tenant.t(), release: Release.t()}} | {:error, term()}
  def install(opts), do: CuratedStack.install(Roles, opts)
end
