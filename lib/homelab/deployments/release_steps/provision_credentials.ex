defmodule Homelab.Deployments.ReleaseSteps.ProvisionCredentials do
  @moduledoc """
  Generates per-deployment credentials (DB password, user, database name, …) once
  and propagates them to every target deployment in the release, so the dependency
  container (e.g. MySQL) and the app container (e.g. Nextcloud) share identical
  values.

  Input (seeded into `resource_handle` at plan time):

    * `"specs"`   — list of `%{"key" =>, "kind" => "password" | "literal",
      "length" =>, "value" =>}`. The `key` is the literal env var name the
      containers expect (e.g. `"MYSQL_PASSWORD"`).
    * `"targets"` — deployment ids to receive the credentials. The release's own
      deployment (`ctx.deployment`) is the canonical owner whose generated value
      is reused on retries (`Environment.get_or_create/3`), keeping the saga idempotent.

  No `compensate/2`: credentials are generate-once and harmless to keep — a retried
  release reuses them. They are removed with the deployment row (FK cascade).
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  require Logger

  alias Homelab.Deployments.Environment

  # No specs means the operator gave both sides the credentials already;
  # generating a second, different password would mismatch the two sides.
  @impl true
  def skip?(step, _ctx) do
    case Map.get(step.resource_handle || %{}, "specs", []) do
      [] -> {:skip, "no credentials to generate for this deployment"}
      _specs -> :run
    end
  end

  @impl true
  def run(step, ctx) do
    app_id = ctx.deployment.id
    specs = Map.get(step.resource_handle, "specs", [])
    targets = Map.get(step.resource_handle, "targets", [app_id])

    with :ok <- each(specs, &provision(&1, app_id, List.delete(targets, app_id))) do
      Logger.info("[provision_credentials] #{length(specs)} secret(s) for deployment #{app_id}")
      {:ok, %{"provisioned" => Enum.map(specs, & &1["key"])}}
    end
  end

  defp provision(%{"key" => key} = spec, app_id, targets) do
    # Canonical, generate-once value lives on the app deployment.
    with {:ok, value} <- Environment.get_or_create(app_id, key, fn -> generate(spec) end) do
      # Propagate the identical value to the other targets (the companion).
      each(targets, &Environment.put_platform(&1, key, value))
    end
  end

  defp each(list, fun) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp generate(%{"kind" => "literal", "value" => value}), do: value
  defp generate(%{"kind" => "password"} = spec), do: random(spec["length"] || 32)
  defp generate(spec), do: spec["value"] || random(32)

  defp random(length) do
    :crypto.strong_rand_bytes(length)
    |> Base.url_encode64(padding: false)
    |> binary_part(0, length)
  end
end
