defmodule Homelab.Observability.StackLink do
  @moduledoc """
  What is asked before a stack is made of apps that are there already: their space, and for
  each role which app plays it.

  A role has two fields. Its app is `"own"` for HIAB's (the one it made for an earlier stack
  in the space, or a new one), `"none"` to leave the role out, or the id of an app somebody
  else set up. That app's action is to keep it or to replace it. Of the roles HIAB cannot
  share (`StackRoles.usable?/1`), keeping an app means HIAB's runs beside it.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Homelab.{Deployments, Repo, Tenants}
  alias Homelab.Deployments.{Access, Netns}
  alias Homelab.Networking.{AppAddress, Hostname}
  alias Homelab.Observability.{Stack, StackInstall, StackRoles, Stacks}

  @own "own"
  @none "none"
  @stores [:metrics, :logs, :traces]

  @app_fields Map.new(StackRoles.all(), &{&1, :"#{&1}_app"})
  @action_fields Map.new(StackRoles.all(), &{&1, :"#{&1}_action"})

  @primary_key false
  embedded_schema do
    field :space, :string
    field :grafana_domain, :string
    field :retention_days, :integer, default: 30

    for {_role, name} <- @app_fields, do: field(name, :string, default: @own)

    for {_role, name} <- @action_fields,
        do: field(name, Ecto.Enum, values: [:keep, :replace], default: :keep)
  end

  @type t :: %__MODULE__{}

  @typedoc "The apps of a role in a space: the one HIAB made, and the others."
  @type candidates :: %{
          atom() => %{
            own: Deployments.Deployment.t() | nil,
            apps: [Deployments.Deployment.t()]
          }
        }

  @doc "The field with the app chosen for `role`."
  def app_field(role), do: Map.fetch!(@app_fields, role)

  @doc "The field with what happens to that app."
  def action_field(role), do: Map.fetch!(@action_fields, role)

  @doc "The active spaces with an app that plays a role."
  @spec spaces() :: [Tenants.Tenant.t()]
  def spaces do
    Enum.filter(Tenants.list_active_tenants(), &any_candidate?(&1.id))
  end

  defp any_candidate?(space_id) do
    Enum.any?(candidates(space_id), fn {_role, found} ->
      found.own != nil or found.apps != []
    end)
  end

  @doc """
  The apps in the space that play each role. One that shares another app's network, or the
  host's, has no name on the space's, so it is not among them.
  """
  @spec candidates(integer()) :: candidates()
  def candidates(space_id) do
    by_role =
      space_id
      |> Deployments.list_deployments_for_tenant()
      |> Repo.preload([:tenant, :app_template, :network_children])
      |> Enum.reject(
        &(Netns.child?(&1) or &1.network_children != [] or Access.host_network_mode?(&1))
      )
      |> Enum.group_by(&{Stacks.own?(&1), role(&1)})

    Map.new(StackRoles.all(), fn role ->
      {role,
       %{
         own: List.first(by_role[{true, role}] || []),
         apps: Enum.sort_by(by_role[{false, role}] || [], & &1.id)
       }}
    end)
  end

  defp role(deployment) do
    if Stacks.own?(deployment),
      do: Enum.find(StackRoles.all(), &(to_string(&1) == deployment.app_template.source_id)),
      else: StackRoles.role_of(Access.effective_image(deployment))
  end

  @doc """
  The link HIAB suggests for a space: every app there is kept, and HIAB adds the rest.
  """
  @spec new(integer()) :: t()
  def new(space_id) do
    choices =
      for {role, %{own: nil, apps: [app | _]}} <- candidates(space_id),
          do: {app_field(role), to_string(app.id)}

    with_address(struct!(%__MODULE__{space: to_string(space_id)}, choices))
  end

  @doc "The link that makes `stack` as it is."
  @spec of_stack(Stack.t()) :: t()
  def of_stack(%Stack{} = stack) do
    members = Map.new(stack.members, &{&1.role, &1.deployment})

    choices = for role <- StackRoles.all(), do: {app_field(role), app_value(members[role])}

    with_address(
      struct!(
        %__MODULE__{
          space: to_string(stack.tenant_id),
          retention_days: stack.retention_days || %__MODULE__{}.retention_days
        },
        choices
      )
    )
  end

  defp app_value(nil), do: @none

  defp app_value(deployment),
    do: if(Stacks.own?(deployment), do: @own, else: to_string(deployment.id))

  defp with_address(link), do: %{link | grafana_domain: address(link)}

  # The address of the Grafana that is replaced is free for the one in its place.
  defp address(link) do
    case chosen(link, :dashboards) do
      {%{domain: domain}, :replace} when is_binary(domain) -> domain
      _ -> AppAddress.suggest("grafana")
    end
  end

  # The app somebody else set up that is chosen for `role`, with what happens to it.
  defp chosen(link, role) do
    id = Map.fetch!(link, app_field(role))

    case Enum.find(candidates(space_id(link))[role].apps, &(to_string(&1.id) == id)) do
      nil -> nil
      app -> {app, Map.fetch!(link, action_field(role))}
    end
  end

  defp space_id(%{space: space}), do: String.to_integer(space)

  @doc """
  `link` as `attrs` change it. Another space has other apps, so it starts over there; and the
  address follows what happens to the Grafana that is there, until it is edited.
  """
  @spec change(t(), map()) :: Ecto.Changeset.t()
  def change(%__MODULE__{} = link, attrs) do
    case attrs["space"] do
      space when space in [nil, link.space] ->
        follow_address(changeset(link, attrs), link, attrs)

      space ->
        if linkable?(space),
          do: changeset(new(String.to_integer(space)), %{}),
          else: changeset(link, attrs)
    end
  end

  defp linkable?(space) do
    with {id, ""} <- Integer.parse(space),
         {:ok, %{status: :active}} <- Tenants.get_tenant(id) do
      any_candidate?(id)
    else
      _no_such_space -> false
    end
  end

  # The changeset's data is the link to change next, so it holds the address that was
  # suggested last and everything else as it was.
  defp follow_address(changeset, link, attrs) do
    edited? = get_field(changeset, :grafana_domain) != link.grafana_domain
    wanted = if edited?, do: link.grafana_domain, else: address(apply_changes(changeset))

    if wanted == link.grafana_domain,
      do: changeset,
      else: changeset(%{link | grafana_domain: wanted}, Map.delete(attrs, "grafana_domain"))
  end

  @doc false
  def changeset(link, attrs) do
    fields =
      [:space, :grafana_domain, :retention_days] ++
        Map.values(@app_fields) ++ Map.values(@action_fields)

    link
    |> cast(attrs, fields)
    |> update_change(:grafana_domain, &Hostname.normalize/1)
    |> validate_required([:space, :retention_days | Map.values(@app_fields)])
    |> validate_inclusion(:retention_days, retention_options(link))
    |> validate_space()
  end

  @doc "How many days a store can keep its data: the usual choices, and what the stack has."
  def retention_options(link),
    do: Enum.sort(Enum.uniq([link.retention_days | StackInstall.retention_days()]))

  # The rest can only be told of a space that is there.
  defp validate_space(changeset) do
    if changeset |> get_field(:space) |> to_string() |> linkable?() do
      changeset |> validate_apps() |> validate_needs() |> validate_address()
    else
      add_error(changeset, :space, "has no apps a stack can be made of")
    end
  end

  defp validate_apps(changeset) do
    candidates = changeset |> apply_changes() |> space_id() |> candidates()

    Enum.reduce(StackRoles.all(), changeset, fn role, changeset ->
      known = [@own, @none | Enum.map(candidates[role].apps, &to_string(&1.id))]

      if get_field(changeset, app_field(role)) in known,
        do: changeset,
        else: add_error(changeset, app_field(role), "is not in this space any more")
    end)
  end

  defp validate_needs(changeset) do
    parts = changeset |> apply_changes() |> parts()

    changeset =
      if parts == %{}, do: add_error(changeset, :space, "needs at least one app"), else: changeset

    Enum.reduce(parts, changeset, fn {role, _part}, changeset ->
      case Enum.reject(StackRoles.needs(role), &is_map_key(parts, &1)) do
        [] ->
          changeset

        missing ->
          names = Enum.map_join(missing, " and ", &StackRoles.template(&1).name)
          add_error(changeset, app_field(role), "does not run without %{apps}", apps: names)
      end
    end)
  end

  defp validate_address(changeset) do
    link = apply_changes(changeset)

    if makes_grafana?(link),
      do: AppAddress.validate(changeset, :grafana_domain, Enum.map(replaced(link), & &1.id)),
      else: changeset
  end

  @doc "The app for each role, as `Homelab.Observability.Stacks.link/1` takes them."
  @spec parts(t()) :: %{atom() => Stacks.part()}
  def parts(%__MODULE__{} = link) do
    for role <- StackRoles.all(),
        part = part(role, Map.fetch!(link, app_field(role)), Map.fetch!(link, action_field(role))),
        into: %{},
        do: {role, part}
  end

  defp part(_role, @none, _action), do: nil
  defp part(_role, @own, _action), do: :own

  defp part(role, id, action) do
    case Integer.parse(id) do
      {id, ""} when action == :replace -> {:own, replacing: id}
      {id, ""} -> if StackRoles.usable?(role), do: {:use, id}, else: :own
      _not_an_id -> nil
    end
  end

  @doc "The apps the link deletes."
  @spec replaced(t()) :: [Deployments.Deployment.t()]
  def replaced(%__MODULE__{} = link),
    do: for(role <- StackRoles.all(), {app, :replace} <- [chosen(link, role)], do: app)

  @doc "Whether the link adds a Grafana, which can have an address."
  @spec makes_grafana?(t()) :: boolean()
  def makes_grafana?(link), do: makes?(link, :dashboards)

  @doc "Whether the link adds an app that stores data, which has to know for how long."
  @spec makes_store?(t()) :: boolean()
  def makes_store?(link), do: Enum.any?(@stores, &makes?(link, &1))

  defp makes?(link, role) do
    case parts(link)[role] do
      nil -> false
      {:use, _id} -> false
      _own -> candidates(space_id(link))[role].own == nil
    end
  end

  @doc """
  Links the stack as `attrs` change `link`. Returns what
  `Homelab.Observability.Stacks.link/1` does, or `{:error, changeset}` when an answer is
  refused.
  """
  def run(link, attrs, linked_by) do
    with {:ok, link} <- link |> changeset(attrs) |> apply_action(:insert) do
      Stacks.link(%{
        space: space_id(link),
        parts: parts(link),
        retention_days: if(makes_store?(link), do: link.retention_days),
        grafana_domain: if(makes_grafana?(link), do: link.grafana_domain),
        linked_by: linked_by
      })
    end
  end

  @doc "Why the stack was not linked, as a sentence."
  @spec describe(term()) :: String.t()
  def describe(:not_in_a_container),
    do:
      "HIAB does not run in a container, so it cannot join the space's network to ask the " <>
        "apps it would use."

  def describe({:apps_refused, reasons}), do: Enum.map_join(reasons, " ", &"#{&1}.")
  def describe(:app_not_found), do: "One of the apps is not in this space any more."

  def describe({:grafana, :data_in_container}),
    do:
      "Grafana keeps its data in its container, which linking replaces. Give it a volume at " <>
        "/var/lib/grafana first."

  def describe({:grafana, {:undecryptable_env, _keys} = reason}), do: describe(reason)

  def describe({:release_in_flight, _id}),
    do: "One of the apps is being deployed. Try again after."

  def describe({:moving_to_own_network, _id}),
    do: "One of the apps is being moved onto a network of its own. Try again after."

  def describe(reason), do: StackInstall.describe(reason)
end
