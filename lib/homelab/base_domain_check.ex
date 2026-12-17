defmodule Homelab.BaseDomainCheck do
  @moduledoc """
  Refuses to start the app when no base domain is configured.

  A base domain comes from `HOMELAB_BASE_DOMAIN` or from the `base_domain` Setting
  (`Homelab.Config.fetch_base_domain/0`). The Setting lives in the database, which
  `config/runtime.exs` cannot read, so this runs as a supervision-tree child: after
  `Homelab.MigrationRunner` has migrated and warmed the settings cache, and before
  anything that registers a route with it (the services that stand up Traefik and its
  dynamic config, and the endpoint whose holding-page plug answers for it).

  Returns `:ignore` when one is configured. Otherwise it logs how to configure one and
  fails to start, which stops the application.
  """

  require Logger

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :temporary
    }
  end

  def start_link(_opts) do
    # A cache miss reads the database, so an unreachable one raises here rather than
    # reading as "nothing saved".
    _ = Homelab.Settings.get("base_domain")

    case Homelab.Config.fetch_base_domain() do
      {:ok, _domain} ->
        :ignore

      {:error, :base_domain_unconfigured} ->
        message = Homelab.Config.base_domain_unconfigured_message()
        Logger.error(message)
        {:error, {:base_domain_unconfigured, message}}
    end
  end
end
