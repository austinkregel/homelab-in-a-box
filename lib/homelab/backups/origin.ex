defmodule Homelab.Backups.Origin do
  @moduledoc """
  Which app a backup is of, as its manifest says it to a HIAB whose database does not.

  A deployment's number alone does not tell: a database that was restored from an older
  backup gives the numbers after it out again. The time the deployment was made is not given
  out again, and a restored database has it unchanged. So a backup is of the deployment that
  has both, or of none. The names in the manifest are for a person to read, and decide
  nothing.
  """

  import Ecto.Query

  alias Homelab.Backups.StoredManifest
  alias Homelab.Deployments.Deployment
  alias Homelab.Repo

  @doc """
  What the manifest of a backup of an app says about it. The deployment has its space and
  its template loaded.
  """
  @spec about(struct(), Deployment.t(), DateTime.t()) :: map()
  def about(job, %Deployment{tenant: space, app_template: template} = deployment, made_at) do
    made_at
    |> StoredManifest.about()
    |> Map.merge(%{
      "trigger" => to_string(job.trigger),
      "app" => %{
        "name" => template.name,
        "slug" => template.slug,
        "space" => space.name,
        "id" => deployment.id,
        "created_at" => created_at(deployment.inserted_at)
      }
    })
  end

  @doc "The deployments there are, for `deployment_id/2`."
  @spec deployments() :: %{{integer(), String.t()} => integer()}
  def deployments do
    from(d in Deployment, select: {d.id, d.inserted_at})
    |> Repo.all()
    |> Map.new(fn {id, inserted_at} -> {{id, created_at(inserted_at)}, id} end)
  end

  @doc "The deployment a manifest is of, or nil."
  @spec deployment_id(map(), map()) :: integer() | nil
  def deployment_id(%{"app" => %{"id" => id, "created_at" => created_at}}, deployments),
    do: deployments[{id, created_at}]

  def deployment_id(_manifest, _deployments), do: nil

  @doc "The app's and the space's name in a manifest, or nil."
  @spec names(map()) :: %{app: String.t(), space: String.t()} | nil
  def names(%{"app" => %{"name" => app, "space" => space}})
      when is_binary(app) and is_binary(space),
      do: %{app: app, space: space}

  def names(_manifest), do: nil

  defp created_at(inserted_at), do: NaiveDateTime.to_iso8601(inserted_at)
end
