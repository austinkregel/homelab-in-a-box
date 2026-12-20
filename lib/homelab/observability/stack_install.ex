defmodule Homelab.Observability.StackInstall do
  @moduledoc """
  What is asked before the observability stack is installed: the space it goes into, the
  address Grafana is opened at, and how long data is kept.
  """

  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query

  alias Homelab.{Config, Repo}
  alias Homelab.Deployments.Deployment
  alias Homelab.Networking.Hostname
  alias Homelab.Observability.Stacks
  alias Homelab.Tenants.Tenant

  @new_space "new"
  @retention_days [7, 30, 90]

  @primary_key false
  embedded_schema do
    field :space, :string, default: @new_space
    field :grafana_domain, :string
    field :retention_days, :integer, default: 30
  end

  @doc "The choices of how many days of data to keep."
  def retention_days, do: @retention_days

  @doc "The install with what HIAB suggests: a new space, and a free address for Grafana."
  def new do
    base = Config.base_domain()
    taken = hosts_in_use()
    name = Enum.find(numbered("grafana"), &(not is_map_key(taken, "#{&1}.#{base}")))
    %__MODULE__{grafana_domain: "#{name}.#{base}"}
  end

  def changeset(install, attrs) do
    install
    |> cast(attrs, [:space, :grafana_domain, :retention_days])
    |> update_change(:grafana_domain, &Hostname.normalize/1)
    |> validate_required([:space, :retention_days])
    |> validate_inclusion(:retention_days, @retention_days)
    |> validate_change(:space, &validate_space/2)
    |> validate_address()
  end

  defp validate_space(:space, @new_space), do: []

  defp validate_space(:space, id) do
    if Enum.any?(Stacks.installable_spaces(), &(to_string(&1.id) == id)),
      do: [],
      else: [space: "is not a space the stack can go into"]
  end

  # Two apps at one address are two Traefik routes for one host, and which of them answers
  # is not defined.
  defp validate_address(changeset) do
    domain = get_field(changeset, :grafana_domain)

    cond do
      is_nil(domain) ->
        changeset

      not Hostname.valid?(domain) ->
        add_error(changeset, :grafana_domain, "is not a valid hostname")

      app = hosts_in_use()[domain] ->
        add_error(changeset, :grafana_domain, "is in use by %{app}", app: app)

      true ->
        changeset
    end
  end

  # Each host an app answers at, with the app's name.
  defp hosts_in_use do
    for d <- Repo.all(from d in Deployment, preload: :app_template),
        host <- [d.domain | Enum.map(d.additional_domains, & &1["host"])],
        is_binary(host),
        into: %{},
        do: {host, d.app_template.name}
  end

  @doc "The name and slug of the space a new install creates: Observability, numbered when taken."
  def new_space do
    taken = MapSet.new(Repo.all(from t in Tenant, select: t.slug))
    slug = Enum.find(numbered("observability"), &(not MapSet.member?(taken, &1)))
    %{slug: slug, name: slug |> String.replace("-", " ") |> String.capitalize()}
  end

  defp numbered(name),
    do: Stream.concat([name], Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{name}-#{&1}"))

  @doc "The spaces to choose from, as `{label, value}`."
  def space_options do
    [
      {"New space: #{new_space().name}", @new_space}
      | Enum.map(Stacks.installable_spaces(), &{&1.name, to_string(&1.id)})
    ]
  end

  @doc """
  Installs the stack as `attrs` say. Returns what `Homelab.Observability.Stacks.install/1`
  does, or `{:error, changeset}` when an answer is refused.
  """
  def run(attrs, linked_by) do
    with {:ok, install} <- new() |> changeset(attrs) |> apply_action(:insert) do
      Stacks.install(%{
        space: space(install.space),
        retention_days: install.retention_days,
        grafana_domain: install.grafana_domain,
        linked_by: linked_by
      })
    end
  end

  defp space(@new_space), do: new_space()
  defp space(id), do: String.to_integer(id)

  @doc "Why the stack was not installed, as a sentence."
  def describe(:stack_exists), do: "There is already an observability stack."

  def describe(:stack_apps_in_space),
    do: "That space has the apps of an unlinked stack. Choose another."

  def describe(:space_not_found), do: "That space no longer exists."

  def describe(:docker_root_unknown),
    do: "Docker did not say where it keeps its data, which cAdvisor and vlagent read."

  def describe({:docker_unreachable, reason}), do: "Docker does not answer: #{inspect(reason)}"
  def describe(reason), do: "It stopped with #{inspect(reason)}."
end
