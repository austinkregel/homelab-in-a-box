defmodule Homelab.Deployments.StackRows do
  @moduledoc """
  The rows behind a stack of apps HIAB installs: the space it goes into and its templates.

  The functions that end in `!` run inside the installer's transaction and roll it back with
  the reason.
  """

  import Ecto.Query

  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments.{Deployment, Environment}
  alias Homelab.Networking.AppAddress
  alias Homelab.{Repo, Tenants}
  alias Homelab.Tenants.Tenant

  @doc """
  The space with the id `space`, which `check` may refuse, or a new one from its attributes.
  Returns it with the space that was created, or nil.
  """
  @spec space!(integer() | map(), (Tenant.t() -> :ok | {:error, term()})) ::
          {Tenant.t(), Tenant.t() | nil}
  def space!(id, check) when is_integer(id) do
    with {:ok, tenant} <- Tenants.get_tenant(id),
         :ok <- check.(tenant) do
      {tenant, nil}
    else
      {:error, :not_found} -> Repo.rollback(:space_not_found)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  def space!(attrs, _check) when is_map(attrs) do
    tenant = value!(Tenants.create_tenant(attrs))
    {tenant, tenant}
  end

  @doc "The name and slug of a new space for a stack: `slug`, numbered when taken."
  @spec new_space(String.t()) :: %{slug: String.t(), name: String.t()}
  def new_space(slug) do
    slug = free(slug, Repo.all(from t in Tenant, select: t.slug))
    %{slug: slug, name: slug |> String.replace("-", " ") |> String.capitalize()}
  end

  @doc "Whether the space has an app made from a template of `source`."
  @spec apps_from?(Tenant.t(), String.t()) :: boolean()
  def apps_from?(tenant, source) do
    Repo.exists?(
      from d in Deployment,
        join: t in assoc(d, :app_template),
        where: d.tenant_id == ^tenant.id and t.source == ^source
    )
  end

  @doc "The template with the `source` and `source_id` of `attrs`, brought up to date or made."
  def template!(attrs) do
    case Repo.get_by(AppTemplate, source: attrs.source, source_id: attrs.source_id) do
      nil ->
        # Slugs are unique across every source, and an app like Grafana may well be there.
        slug = free(attrs.slug, Repo.all(from t in AppTemplate, select: t.slug))
        insert!(AppTemplate.changeset(%AppTemplate{}, %{attrs | slug: slug}))

      template ->
        template
        |> AppTemplate.changeset(Map.delete(attrs, :slug))
        |> Repo.update()
        |> value!()
    end
  end

  defp free(slug, taken) do
    taken = MapSet.new(taken)
    slug |> AppAddress.numbered() |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  @doc """
  A new deployment with HIAB's own variables: `env`, which can be read in the UI, and
  `secrets`, which are masked there.
  """
  @spec deployment!(map(), env :: map(), secrets :: map()) :: Deployment.t()
  def deployment!(attrs, env, secrets) do
    deployment = insert!(Deployment.changeset(%Deployment{}, attrs))

    for {values, secret?} <- [{env, false}, {secrets, true}], {key, value} <- values do
      :ok = Environment.put_platform(deployment.id, key, value, secret: secret?)
    end

    deployment
  end

  @doc "The inserted record."
  def insert!(changeset), do: changeset |> Repo.insert() |> value!()

  @doc "The record of a write."
  def value!({:ok, record}), do: record
  def value!({:error, reason}), do: Repo.rollback(reason)
end
