defmodule Homelab.Deployments.DeployFailure do
  @moduledoc """
  What to tell the operator about a deploy that failed. When its container did not come up:
  what it did, and what in the app's settings may be the cause
  (`Homelab.Deployments.RouteHold`).
  """

  require Logger

  alias Homelab.{Deployments, Infrastructure, Networking}
  alias Homelab.Deployments.{CrossSpaceNames, RouteHold}
  alias Homelab.System.DockerDisk

  @doc """
  The text for the `reason` of a failed release step. `nil` when it is not about a container
  that did not come up, and the orchestrator gave no text of its own.
  """
  @spec describe(term()) :: String.t() | nil
  def describe({:deploy_failed, id, reason, restore}) do
    with "" <> text <- describe({:deploy_failed, id, reason}),
         do: "#{text} Its previous container could not be looked at: #{inspect(restore)}"
  end

  def describe({:deploy_failed, id, {:replacement_not_proven, _container, why}}),
    do: describe(id, new_container(why))

  def describe({:deploy_failed, _id, message}) when is_binary(message), do: message
  def describe({:adopt_deploy_failed, _id, message}) when is_binary(message), do: message

  def describe({:stopped_before_up, id, _state}),
    do: describe(id, "its container started and stopped again")

  def describe({:restarted_before_up, id}),
    do: describe(id, "its container stopped and Docker started it again")

  def describe({:health_timeout, id}),
    do: describe(id, "its container was not up, or not healthy, when the time for it was over")

  def describe(_reason), do: nil

  @doc """
  `describe/1` for a step of an install, or for what could not be removed again, which is
  always a sentence: the page that started the install shows it, and the apps it is about
  are gone by then.
  """
  @spec describe_install(term()) :: String.t()
  def describe_install(reason) when is_binary(reason), do: reason
  def describe_install(reason), do: describe(reason) || of_install(reason)

  defp of_install({:image_not_pulled, _id, {:pull_failed, image, reason}}),
    do: "#{image} could not be pulled. #{docker(reason)}"

  defp of_install({:image_not_pulled, _id, {:pull_failed, image, reason, {_check, registry}}}) do
    "#{image} could not be pulled, and HIAB could not ask its registry for it: " <>
      "#{inspect(registry)}. #{docker(reason)}"
  end

  defp of_install({:deploy_failed, id, reason}),
    do: "#{name(id)} could not be started. #{docker(reason)}"

  defp of_install({:publish_dns_failed, _id, reasons}) do
    "Its address was not written to DNS: " <>
      (reasons |> List.wrap() |> Enum.map_join("; ", &text/1))
  end

  defp of_install({:install_volumes_not_deleted, reasons}),
    do: "Its volumes were not deleted: #{Enum.join(reasons, "; ")}"

  defp of_install({:dns_deletion_failed, failures}),
    do: "Its DNS records were not deleted: #{Networking.describe_deletion_failure(failures)}"

  defp of_install(reason), do: "It stopped with #{inspect(reason)}."

  defp name(id), do: Deployments.get_deployment!(id).app_template.name

  # What Docker's client returned, or the orchestrator made of it.
  defp docker({kind, _} = reason) when kind in [:connection_error, :not_found, :conflict],
    do: DockerDisk.error_message(reason)

  defp docker({:http_error, _status, _body} = reason), do: DockerDisk.error_message(reason)
  defp docker({:pull_failed, message}), do: "Docker said: #{text(message)}"
  defp docker(reason), do: "Docker said: #{text(reason)}"

  @doc "An error's `reason` as it is saved and shown: a text as it is, anything else inspected."
  @spec text(term()) :: String.t()
  def text(reason) when is_binary(reason), do: reason
  def text(reason), do: inspect(reason)

  # What an app behind a VPN container names is found under that container's deployment.
  defp describe(id, what) do
    deployment = Deployments.get_deployment!(id)
    cause = cause(deployment.network_parent_id || id)

    Enum.join(
      ["#{deployment.app_template.name} did not come up: #{what}." | List.wrap(cause)],
      " "
    )
  end

  defp new_container({:exited, _status, code}), do: "its new container exited with code #{code}"

  defp new_container({:restarted, _times}),
    do: "its new container stopped and Docker started it again"

  defp new_container({:unhealthy, output}) when output in [nil, ""],
    do: "its new container was still unhealthy when the time for it was over"

  defp new_container({:unhealthy, output}),
    do:
      "its new container was still unhealthy when the time for it was over. Its health " <>
        "check said: #{output}"

  defp new_container({:health, _starting}),
    do: "its new container had not passed its health check when the time for it was over"

  defp new_container({:running_since, _started_at}),
    do: "its new container had not run for long enough when the time for it was over"

  defp new_container({:not_running, status}), do: "its new container is #{status}"

  defp new_container(why), do: "HIAB could not see its new container run: #{inspect(why)}"

  defp cause(id) do
    case CrossSpaceNames.links(Infrastructure.internal_network(), [id]) do
      {:ok, links} ->
        RouteHold.failed(links[id])

      {:error, reason} ->
        Logger.warning(
          "[deploy] deployment ##{id} did not come up, and whether it names an app of " <>
            "another space is not known: #{inspect(reason)}"
        )

        nil
    end
  end
end
