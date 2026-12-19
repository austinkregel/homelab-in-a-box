defmodule Homelab.SelfContainer do
  @moduledoc """
  The container HIAB itself runs in, when it runs in one.
  """

  alias Homelab.ContainerId
  alias Homelab.Docker.Client

  @doc "The container's id, or nil when HIAB does not run in a container."
  @spec id() :: String.t() | nil
  def id do
    hostname = System.get_env("HOSTNAME")
    if ContainerId.hostname?(hostname), do: hostname, else: id_from_cgroup()
  end

  defp id_from_cgroup do
    with {:ok, content} <- File.read("/proc/self/cgroup"),
         [_, id] <- Regex.run(~r|/docker/([a-f0-9]{64})|, content) do
      id
    else
      _ -> nil
    end
  end

  @doc """
  Puts HIAB on `network`, so it can reach the containers there by name. Being on it
  already is success.
  """
  @spec join(String.t()) :: :ok | {:error, term()}
  def join(network) do
    case id() do
      nil -> {:error, :not_in_a_container}
      id -> join(network, id)
    end
  end

  defp join(network, id) do
    with {:ok, false} <- on?(network, id),
         {:error, reason} <- Client.post("/networks/#{network}/connect", %{"Container" => id}) do
      {:error, {:network_not_joined, network, reason}}
    else
      {:ok, _on_it_now} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp on?(network, id) do
    case Client.get("/containers/#{id}/json") do
      {:ok, %{"NetworkSettings" => %{"Networks" => networks}}} when is_map(networks) ->
        {:ok, is_map_key(networks, network)}

      {:ok, _body} ->
        {:error, {:own_container_unreadable, id}}

      {:error, reason} ->
        {:error, {:own_container_unreadable, id, reason}}
    end
  end
end
