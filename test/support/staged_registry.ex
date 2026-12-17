defmodule HomelabWeb.StagedRegistry do
  @moduledoc """
  A container registry for search tests whose `search/2` answers what the test staged in
  the `:staged_registry` app env. `search/2` runs in a task the page starts, which does
  not inherit the test's process dictionary, so tests using it must be `async: false`.

    * `{:ok, entries}` or `{:error, reason}` is returned as it is.
    * `{:raise, message}` raises.
    * `{:hold, test_pid}` sends `{:registry_searching, searcher_pid}` to `test_pid` and
      waits for `:release`, then returns `{:ok, []}`. It stands in for a registry that is
      slow to answer.
  """
  @behaviour Homelab.Behaviours.ContainerRegistry

  @impl true
  def driver_id, do: "staged_registry"

  @impl true
  def display_name, do: "Staged Registry"

  @impl true
  def description, do: "Registry stub that answers what the test staged"

  @impl true
  def capabilities, do: [:search]

  @impl true
  def search(_query, _opts) do
    case Application.fetch_env!(:homelab, :staged_registry) do
      {:hold, test_pid} ->
        send(test_pid, {:registry_searching, self()})

        receive do
          :release -> {:ok, []}
        end

      {:raise, message} ->
        raise message

      result ->
        result
    end
  end

  @impl true
  def full_image_ref(name, tag), do: "#{name}:#{tag}"

  @impl true
  def pull_auth_config, do: {:error, :not_configured}

  @impl true
  def configured?, do: true
end
