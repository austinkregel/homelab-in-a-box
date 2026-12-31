defmodule Homelab.Deployments.FailedInstall do
  @moduledoc """
  Takes back an install whose first release was rolled back: its apps, the volumes they were
  given, and the space made for them.

  Only a release planned with `plan/2` is an install. The volumes go with the apps because
  a database keeps the password it was first started with, and the next install generates
  another.

  `ReleaseRunner` calls `delete_dns_records/1` and `delete_volumes/1` while the release is
  still rolling back, so an interrupted run tries again, and `delete_apps!/1` in the
  transaction that settles it.
  """

  import Ecto.Query

  alias Homelab.{Backups, Networking, Repo, Stalwart, Storage}
  alias Homelab.Deployments.{Deployment, Release, Releases}
  alias Homelab.Tenants.Tenant

  @attempts 30

  @doc """
  The plan of an install's release. `volumes` are the names of the volumes it creates, none
  of which exist yet, and `space` is the space made for it, or nil.
  """
  @spec plan([String.t()], Tenant.t() | nil) :: map()
  def plan(volumes, space),
    do: %{"kind" => "install", "volumes" => volumes, "space_id" => space && space.id}

  @doc "Whether `release` is an app's or a stack's install."
  @spec install?(Release.t()) :: boolean()
  def install?(%Release{plan: plan}), do: plan["kind"] == "install"

  @doc """
  Deletes the DNS records the install's apps still hold, as removing an app does. The
  release's own rollback deletes the ones it created; these are the ones it took over from a
  row that was there before. One the provider refuses to delete is an error, and the apps
  stay.
  """
  @spec delete_dns_records(Release.t()) ::
          :ok | {:error, {:dns_deletion_failed, [{String.t(), String.t()}]}}
  def delete_dns_records(%Release{plan: %{"kind" => "install"}} = release) do
    release
    |> Releases.deployed_ids()
    |> Enum.reduce_while(:ok, fn id, :ok ->
      case Networking.cleanup_deployment_dns_records(id) do
        :ok -> {:cont, :ok}
        refused -> {:halt, refused}
      end
    end)
  end

  def delete_dns_records(%Release{}), do: :ok

  @doc """
  Deletes the volumes the install created. One that another app mounts by now is kept. Any
  that cannot be deleted is an error, and the apps stay.
  """
  @spec delete_volumes(Release.t()) :: :ok | {:error, term()}
  def delete_volumes(%Release{plan: %{"kind" => "install", "volumes" => volumes}} = release) do
    ids = Releases.deployed_ids(release)
    with :ok <- Stalwart.release_volumes(ids), do: delete_volumes(volumes, ids)
  end

  def delete_volumes(%Release{}), do: :ok

  defp delete_volumes(volumes, ids) do
    consumers = Storage.consumer_index()

    failures =
      for name <- volumes,
          Enum.all?(consumers[{"volume", name}] || [], &(&1.deployment_id in ids)),
          {:error, reason} <- [delete_volume(name, @attempts)],
          do: reason

    if failures == [], do: :ok, else: {:error, {:install_volumes_not_deleted, failures}}
  end

  # Swarm removes a service before its containers have stopped, and a volume is in use until
  # they have.
  defp delete_volume(name, attempts) do
    case Storage.delete_volume(name, force: true) do
      {:error, _reason} when attempts > 1 ->
        Process.sleep(Application.get_env(:homelab, :failed_install_retry_ms, 1_000))
        delete_volume(name, attempts - 1)

      result ->
        result
    end
  end

  @doc """
  Deletes the install's deployments, which takes the release with them, and its space when
  nothing else is in it. Runs in the caller's transaction.
  """
  @spec delete_apps!(Release.t()) :: :ok
  def delete_apps!(%Release{plan: plan} = release) do
    Repo.delete_all(from d in Deployment, where: d.id in ^Releases.deployed_ids(release))

    if id = plan["space_id"] do
      Repo.delete_all(
        from t in Tenant,
          as: :space,
          where: t.id == ^id,
          where: not exists(from d in Deployment, where: d.tenant_id == parent_as(:space).id)
      )
    end

    :ok
  end

  @doc "Tells the pages that show the apps in `ids` that they are gone, and why."
  @spec announce([integer()], String.t()) :: :ok
  def announce(ids, reason) do
    for id <- ids do
      :ok = Backups.announce_deployment_change(id)
      Phoenix.PubSub.broadcast(Homelab.PubSub, Releases.topic(id), {:install_undone, reason})
    end

    :ok
  end
end
