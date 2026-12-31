defmodule Homelab.Deployments.ReleaseSteps.AdoptCredentials do
  @moduledoc """
  Imports the user-supplied environment of the container being adopted into the
  deployment's environment, so the managed replacement starts with the same
  credentials the original used.

  It diffs the live container's env against the image's baked-in env and keeps
  only the pairs the operator actually set (dropping image defaults and the
  always-noise `PATH`/`HOME`). Each surviving pair is stored encrypted via
  `Environment.put_platform/4`, which leaves a value the operator has set as it is.
  Zero user env is an honest success.

  Expects `step.resource_handle` with `"container"` (id/name) and `"image"`.
  `compensate/2` deletes exactly the keys it imported.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  require Logger

  alias Homelab.Deployments.Environment
  alias Homelab.Deployments.Migrate.ContainerControl

  @always_drop ~w(PATH HOME)

  @impl true
  def run(step, ctx) do
    container = step.resource_handle["container"]
    image = step.resource_handle["image"]

    with {:ok, container_env} <- ops().env(container),
         {:ok, image_env} <- image_env(image) do
      {imported, kept} =
        container_env
        |> user_supplied_env(image_env)
        |> Enum.split_with(fn {key, value} ->
          Environment.put_platform(ctx.deployment.id, key, value) == :ok
        end)

      keys = Enum.map(imported, &elem(&1, 0))
      Logger.info("[adopt_credentials] imported #{length(keys)} env var(s) for #{container}")

      if kept != [] do
        names = Enum.map_join(kept, ", ", &elem(&1, 0))
        Logger.info("[adopt_credentials] kept the operator's own value of #{names}")
      end

      {:ok, %{"imported_keys" => keys, "container" => container}}
    else
      {:error, reason} -> {:error, {:adopt_credentials_failed, container, reason}}
    end
  end

  @impl true
  def compensate(step, ctx) do
    keys = step.resource_handle["imported_keys"] || []
    {:ok, _count} = Environment.delete_platform(ctx.deployment.id, keys)
    :ok
  end

  # Keep only pairs whose value differs from the image default, minus PATH/HOME.
  defp user_supplied_env(container_env, image_env) do
    container_env
    |> Enum.reject(fn {key, value} ->
      key in @always_drop or Map.get(image_env, key) == value
    end)
    |> Map.new()
  end

  # An adopted image may not be pullable/inspectable; treat inspection failure as
  # "no baked-in env" rather than failing the whole import.
  defp image_env(nil), do: {:ok, %{}}

  defp image_env(image) do
    case ops().image_env(image) do
      {:ok, env} -> {:ok, env}
      {:error, _reason} -> {:ok, %{}}
    end
  end

  defp ops, do: Application.get_env(:homelab, :container_ops, ContainerControl)
end
