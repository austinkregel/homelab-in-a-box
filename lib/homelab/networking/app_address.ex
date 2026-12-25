defmodule Homelab.Networking.AppAddress do
  @moduledoc """
  The address an app is opened at, in the forms that ask for one before it is installed.
  """

  import Ecto.Changeset
  import Ecto.Query

  alias Homelab.{Config, Repo}
  alias Homelab.Deployments.Deployment
  alias Homelab.Networking.Hostname

  @doc "An address for `name` under the base domain that no app has."
  @spec suggest(String.t()) :: String.t()
  def suggest(name) do
    base = Config.base_domain()
    taken = hosts_in_use([])
    free = Enum.find(numbered(name), &(not is_map_key(taken, "#{&1}.#{base}")))
    "#{free}.#{base}"
  end

  @doc "`name`, then `name-2`, `name-3` and so on."
  @spec numbered(String.t()) :: Enumerable.t()
  def numbered(name),
    do: Stream.concat([name], Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{name}-#{&1}"))

  @doc """
  Checks the address in `field`, which may be nil. The addresses of the deployments in
  `except` are free: they are being deleted.

  Two apps at one address are two Traefik routes for one host, and which of them answers is
  not defined.
  """
  @spec validate(Ecto.Changeset.t(), atom(), [integer()]) :: Ecto.Changeset.t()
  def validate(changeset, field, except \\ []) do
    domain = get_field(changeset, field)

    cond do
      is_nil(domain) ->
        changeset

      not Hostname.valid?(domain) ->
        add_error(changeset, field, "is not a valid hostname")

      app = hosts_in_use(except)[domain] ->
        add_error(changeset, field, "is in use by %{app}", app: app)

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
