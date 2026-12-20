defmodule Homelab.Observability.ReplacedApps do
  @moduledoc """
  What is lost when apps are replaced, for the person who decides it: the volumes that are
  deleted with each, how much is in them, and whether a backup holds it.

  The sizes come from the daemon, which counts every file to tell them. That takes seconds
  on a host with a lot of data, so this is read in a task.
  """

  alias Homelab.{Backups, Storage}
  alias Homelab.Deployments.{Deployment, SpecBuilder}
  alias Homelab.Docker.Client

  @typedoc """
    * `size` - in bytes, or nil when the daemon did not say
    * `folder` - the folder on the host that holds the files of the volume, or nil when
      they are in the volume. A folder stays when its volume is deleted
    * `backed_up_at` - when the newest backup holding it was made, or nil
  """
  @type volume :: %{
          name: String.t(),
          size: non_neg_integer() | nil,
          folder: String.t() | nil,
          backed_up_at: DateTime.t() | nil
        }

  @typedoc """
    * `stays` - the other volumes and folders the app mounts, which are not deleted
    * `addresses` - where the app is opened
  """
  @type app :: %{
          id: integer(),
          name: String.t(),
          volumes: [volume()],
          stays: [String.t()],
          addresses: [String.t()]
        }

  @doc "What goes with each of `deployments`, or why the daemon could not say."
  @spec read([Deployment.t()]) :: {:ok, [app()]} | {:error, term()}
  def read(deployments) do
    consumers = Storage.consumer_index()
    sizes = sizes(Storage.docker_usage())

    Enum.reduce_while(deployments, {:ok, []}, fn deployment, {:ok, apps} ->
      case app(deployment, Storage.own_volumes(deployment, consumers), sizes) do
        {:ok, app} -> {:cont, {:ok, apps ++ [app]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp sizes({:ok, %{volumes: %{items: items}}}), do: Map.new(items, &{&1.name, &1.size})
  defp sizes({:error, _not_counted}), do: %{}

  defp app(deployment, own, sizes) do
    coverage = Backups.mount_coverage(deployment)
    held = for %{state: :protected, source: source} <- coverage, do: source

    made =
      deployment.id |> Backups.list_backup_jobs_for_deployment() |> Backups.last_restorable_at()

    with {:ok, folders} <- folders(own) do
      {:ok,
       %{
         id: deployment.id,
         name: deployment.app_template.name,
         volumes:
           for name <- own do
             %{
               name: name,
               size: sizes[name],
               folder: folders[name],
               backed_up_at: if(name in held, do: made)
             }
           end,
         stays: for(%{source: s} <- SpecBuilder.volumes(deployment), s not in own, do: s),
         addresses: addresses(deployment)
       }}
    end
  end

  # A volume made of a folder on the host says which. One that was never created has no
  # files anywhere.
  defp folders(names) do
    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, folders} ->
      case Client.get("/volumes/#{name}") do
        {:ok, %{"Options" => %{"device" => "/" <> _ = folder}}} ->
          {:cont, {:ok, Map.put(folders, name, folder)}}

        {:ok, _volume} ->
          {:cont, {:ok, folders}}

        {:error, {:not_found, _}} ->
          {:cont, {:ok, folders}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp addresses(%{domain: domain, additional_domains: others}),
    do: Enum.filter([domain | Enum.map(others, & &1["host"])], &is_binary/1)
end
