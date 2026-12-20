defmodule Homelab.Observability.GrafanaAddress do
  @moduledoc """
  The address the observability stack's Grafana is opened at, in the forms that ask for it.
  """

  import Ecto.Changeset
  import Ecto.Query

  alias Homelab.{Config, Repo}
  alias Homelab.Deployments.Deployment
  alias Homelab.Networking.Hostname

  @doc "An address under the base domain that no app has."
  @spec suggest() :: String.t()
  def suggest do
    base = Config.base_domain()
    taken = hosts_in_use([])
    name = Enum.find(numbered("grafana"), &(not is_map_key(taken, "#{&1}.#{base}")))
    "#{name}.#{base}"
  end

  @doc "`name`, then `name-2`, `name-3` and so on."
  @spec numbered(String.t()) :: Enumerable.t()
  def numbered(name),
    do: Stream.concat([name], Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{name}-#{&1}"))

  @doc """
  Checks `:grafana_domain`, which may be nil. The addresses of the deployments in `except`
  are free: they are being deleted.

  Two apps at one address are two Traefik routes for one host, and which of them answers is
  not defined.
  """
  @spec validate(Ecto.Changeset.t(), [integer()]) :: Ecto.Changeset.t()
  def validate(changeset, except \\ []) do
    domain = get_field(changeset, :grafana_domain)

    cond do
      is_nil(domain) ->
        changeset

      not Hostname.valid?(domain) ->
        add_error(changeset, :grafana_domain, "is not a valid hostname")

      app = hosts_in_use(except)[domain] ->
        add_error(changeset, :grafana_domain, "is in use by %{app}", app: app)

      true ->
        changeset
    end
  end

  # Each host an app answers at, with the app's name.
  defp hosts_in_use(except) do
    for d <- Repo.all(from d in Deployment, where: d.id not in ^except, preload: :app_template),
        host <- [d.domain | Enum.map(d.additional_domains, & &1["host"])],
        is_binary(host),
        into: %{},
        do: {host, d.app_template.name}
  end
end
