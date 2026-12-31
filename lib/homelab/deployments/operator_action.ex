defmodule Homelab.Deployments.OperatorAction do
  @moduledoc """
  A Stop, a Restart or a removal while it is running.

  None of them is a release, and each waits on the orchestrator for a while before the row
  says what it did. The move onto a route network (`Homelab.Deployments.RouteMove`) starts
  by itself, so it has to be told: a move planned in the middle of a Stop would find the
  container gone, create another, and the app would be up again.

  `run/3` refuses while a move has the app, and `Deployments.plan_route_move/1` refuses
  while an action is running. Both decide under `Homelab.Backups.Hold.locked/1`, so one of
  them always sees the other.

  An action belongs to the process that runs it, and ends with it.
  """

  alias Homelab.Backups.Hold

  def child_spec(_opts), do: Registry.child_spec(keys: :duplicate, name: __MODULE__)

  @doc """
  Runs `action` for `deployment_ids` once `check` returns `:ok`, and returns what it
  returns. What else `check` returns is the refusal.
  """
  @spec run([integer()], (-> :ok | refusal), (-> result)) :: result | refusal
        when result: term(), refusal: {:error, term()}
  def run(deployment_ids, check, action) do
    with :ok <- Hold.locked(fn -> register_if(check.(), deployment_ids) end),
         do: run_registered(deployment_ids, action)
  end

  defp register_if(:ok, deployment_ids), do: register(deployment_ids)
  defp register_if(refusal, _deployment_ids), do: refusal

  defp run_registered(deployment_ids, action) do
    action.()
  after
    Enum.each(deployment_ids, &Registry.unregister(__MODULE__, &1))
  end

  defp register(deployment_ids) do
    Enum.each(deployment_ids, &({:ok, _owner} = Registry.register(__MODULE__, &1, nil)))
  end

  @doc "Whether an action is running for `deployment_id`."
  @spec running?(integer()) :: boolean()
  def running?(deployment_id), do: Registry.lookup(__MODULE__, deployment_id) != []
end
