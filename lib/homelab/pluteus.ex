defmodule Homelab.Pluteus do
  @moduledoc """
  Installs Pluteus, a household media library: the four apps of `Homelab.Pluteus.Roles` in
  one space, deployed by one release.

  An install that fails leaves nothing. Until the release starts its rows are taken back
  here, and after that by `Homelab.Deployments.FailedInstall`.
  """

  import Ecto.Query
  import Homelab.Deployments.StackRows, only: [insert!: 1, space!: 2, template!: 1, value!: 1]

  alias Homelab.{Backups, Deployments, Repo, Storage, Tenants}
  alias Homelab.Deployments.{Deployment, FailedInstall, Release, Releases, SpecBuilder, StackRows}
  alias Homelab.Docker.Network
  alias Homelab.Pluteus.Roles
  alias Homelab.Services.ActivityLog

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
  @spec spaces() :: [Tenants.Tenant.t()]
  def spaces, do: Enum.filter(Tenants.list_active_tenants(), &installed?/1)

  @doc "The active spaces `install/1` takes."
  @spec installable_spaces() :: [Tenants.Tenant.t()]
  def installable_spaces, do: Enum.reject(Tenants.list_active_tenants(), &installed?/1)

  defp installed?(tenant), do: StackRows.apps_from?(tenant, Roles.source())

  @doc """
  Creates Pluteus's apps and starts the release that deploys them.

  Refused with `{:error, :pluteus_in_space}` in a space that has it, and with
  `{:error, {:volumes_exist, names}}` where an earlier one's volumes are: its databases have
  a password that nothing knows any more.
  """
  @spec install(install_opts()) ::
          {:ok, %{space: Tenants.Tenant.t(), release: Release.t()}} | {:error, term()}
  def install(opts) do
    with {:ok, made} <- create(opts),
         {:ok, release} <- deploy(made) do
      for %{id: id} <- made.deployments, do: Backups.announce_deployment_change(id)
      ActivityLog.info("deploy", "Installing Pluteus in #{made.space.name}")
      {:ok, %{space: made.space, release: release}}
    end
  end

  defp create(opts) do
    Repo.transaction(fn ->
      {space, created_space} =
        space!(opts.space, &if(installed?(&1), do: {:error, :pluteus_in_space}, else: :ok))

      templates = Map.new(Roles.all(), &{&1, template!(Roles.template(&1))})

      context =
        Map.merge(opts, %{
          hosts:
            Map.new(templates, fn {role, t} -> {role, SpecBuilder.service_name(space, t)} end),
          storage_volume:
            SpecBuilder.volume_name(space.slug, templates.app.slug, Roles.storage_path()),
          generated: Roles.generate()
        })

      deployments =
        for role <- Roles.all(), do: deployment!(role, space, templates[role], context)

      %{space: space, created_space: created_space, deployments: deployments}
    end)
  end

  defp deployment!(role, space, template, context) do
    # The template is shared, and an install in another space can move it to a new version.
    attrs =
      role
      |> Roles.deployment(context)
      |> Map.merge(%{
        tenant_id: space.id,
        app_template_id: template.id,
        image_override: template.image
      })

    deployment = insert!(Deployment.changeset(%Deployment{}, attrs))

    for {key, value} <- Roles.secrets(role, context),
        do: value!(Releases.put_secret(deployment.id, key, value))

    deployment = Deployments.with_associations(deployment)
    :ok = Backups.leave_out(deployment, Roles.not_backed_up(role, context))
    deployment
  end

  defp deploy(%{space: space, deployments: deployments} = made) do
    volumes = volumes(deployments)
    {companions, [app]} = Enum.split(deployments, -1)

    with :ok <- none_exist(volumes),
         :ok <- Network.ensure_for_workload(SpecBuilder.tenant_network(space)),
         {:ok, release} <-
           Deployments.deploy_release(app, companions,
             plan: FailedInstall.plan(volumes, made.created_space)
           ) do
      {:ok, release}
    else
      {:error, reason} ->
        discard(made)
        {:error, reason}
    end
  end

  defp volumes(deployments) do
    Enum.uniq(
      for deployment <- deployments,
          %{type: "volume", source: name} <- SpecBuilder.volumes(deployment),
          do: name
    )
  end

  defp none_exist(volumes) do
    with {:ok, names} <- Storage.volume_names() do
      case Enum.filter(volumes, &(&1 in names)) do
        [] -> :ok
        existing -> {:error, {:volumes_exist, existing}}
      end
    end
  end

  defp discard(made) do
    ids = Enum.map(made.deployments, & &1.id)

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.delete_all(from d in Deployment, where: d.id in ^ids)
        if made.created_space, do: Repo.delete!(made.created_space)
      end)

    :ok
  end
end
