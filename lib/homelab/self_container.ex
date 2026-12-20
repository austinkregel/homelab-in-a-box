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

  @doc "Whether HIAB is on `network`. Outside a container it is on none."
  @spec on?(String.t()) :: {:ok, boolean()} | {:error, term()}
  def on?(network) do
    case id() do
      nil -> {:ok, false}
      id -> on?(network, id)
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

  @doc """
  Takes HIAB off `network`. Not being on it already is success, and so is not running in a
  container.
  """
  @spec leave(String.t()) :: :ok | {:error, term()}
  def leave(network) do
    case id() do
      nil -> :ok
      id -> leave(network, id)
    end
  end

  defp leave(network, id) do
    with {:ok, true} <- on?(network, id),
         {:error, reason} <-
           Client.post("/networks/#{network}/disconnect", %{"Container" => id}) do
      {:error, {:network_not_left, network, reason}}
    else
      {:ok, _off_it_now} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Restarts the container, and HIAB with it. The daemon carries the restart out although
  this request ends with the process that made it, so only a refusal is ever returned.
  """
  @spec restart() :: :ok | {:error, term()}
  def restart do
    with id when is_binary(id) <- id(),
         {:error, reason} <- Client.post("/containers/#{id}/restart") do
      {:error, {:not_restarted, reason}}
    else
      nil -> {:error, :not_in_a_container}
      {:ok, _} -> :ok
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
