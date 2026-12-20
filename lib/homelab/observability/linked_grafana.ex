defmodule Homelab.Observability.LinkedGrafana do
  @moduledoc """
  A Grafana that was there before the observability stack, given HIAB's data sources beside
  its own.

  Grafana reads every file in its folder of provisioned data sources, so HIAB adds one file
  to whatever the app mounts there, or mounts a volume there when it mounts nothing. Its
  settings, its dashboards and its other data sources are not touched.

  Both changes take a new container, so the app has to keep its data outside of it.
  """

  alias Homelab.Backups.Contents
  alias Homelab.Deployments.{Access, Deployment, SpecBuilder}
  alias Homelab.Docker.HelperContainer
  alias Homelab.Observability.StackRoles

  @doc """
  What has to change on the deployment, as attributes for its changeset. There is nothing
  to change when it has been linked before.

  Refused with `{:error, :data_in_container}` when its data would be lost with its
  container.
  """
  @spec changes(Deployment.t()) :: {:ok, map()} | {:error, :data_in_container}
  def changes(%Deployment{} = deployment) do
    if keeps_data?(deployment),
      do: {:ok, Map.merge(plugins(deployment), volumes(deployment))},
      else: {:error, :data_in_container}
  end

  # SQLite and its file is what Grafana uses unless it is told of a database elsewhere.
  defp keeps_data?(deployment) do
    env = env(deployment)
    data = env["GF_PATHS_DATA"] || "/var/lib/grafana"

    env["GF_DATABASE_TYPE"] in ["mysql", "postgres"] or
      env["GF_DATABASE_URL"] not in [nil, ""] or
      Enum.any?(
        SpecBuilder.volumes(deployment),
        &(Contents.within?(data, &1.target) or Contents.within?(&1.target, data))
      )
  end

  defp plugins(deployment) do
    installed = env(deployment)["GF_PLUGINS_PREINSTALL"]

    case StackRoles.grafana_plugins(installed) do
      ^installed ->
        %{}

      plugins ->
        overrides = Map.put(deployment.env_overrides || %{}, "GF_PLUGINS_PREINSTALL", plugins)
        %{env_overrides: overrides}
    end
  end

  defp volumes(deployment) do
    case mount(deployment) do
      nil ->
        added = %{"container_path" => folder(deployment), "type" => "volume"}
        %{volumes_override: Access.effective_volumes(deployment) ++ [added]}

      _mount ->
        %{}
    end
  end

  @doc "The folder Grafana reads its provisioned data sources from."
  @spec folder(Deployment.t()) :: String.t()
  def folder(deployment), do: Path.join(provisioning(deployment), "datasources")

  defp provisioning(deployment),
    do: env(deployment)["GF_PATHS_PROVISIONING"] || StackRoles.config_path(:dashboards)

  defp env(%{app_template: template, env_overrides: overrides}),
    do: Map.merge(template.default_env || %{}, overrides || %{})

  # What the app mounts where its data sources are, the innermost mount when there are more.
  defp mount(deployment) do
    folder = folder(deployment)

    deployment
    |> SpecBuilder.volumes()
    |> Enum.filter(&Contents.within?(folder, &1.target))
    |> Enum.max_by(&length(Path.split(&1.target)), fn -> nil end)
  end

  @doc """
  Writes `files`, given as `{path under the provisioning folder, contents}`, into what the
  app mounts there.

  They are written through a container of the app's own image. The daemon fills a new volume
  with what the image has in that folder, which the app would not see any more otherwise.
  """
  @spec write(Deployment.t(), [{String.t(), iodata()}]) :: :ok | {:error, term()}
  def write(deployment, files) do
    with {:ok, mount} <- mounted(deployment),
         {:ok, helper} <- HelperContainer.create_from(helper(deployment, mount)) do
      "/" <> root = provisioning(deployment)
      files = for {path, contents} <- files, do: {Path.join(root, path), contents}
      written = HelperContainer.put_files(helper, files)

      with :ok <- HelperContainer.remove(helper), do: written
    end
  end

  defp mounted(deployment) do
    case mount(deployment) do
      nil -> {:error, {:config_not_mounted, folder(deployment)}}
      mount -> {:ok, mount}
    end
  end

  defp helper(deployment, mount) do
    %{
      "Image" => Access.effective_image(deployment),
      "Labels" => %{"homelab.helper" => "observability-config"},
      "HostConfig" => %{
        "NetworkMode" => "none",
        "Mounts" => [
          %{"Type" => mount.type, "Source" => mount.source, "Target" => mount.target}
        ]
      }
    }
  end
end
