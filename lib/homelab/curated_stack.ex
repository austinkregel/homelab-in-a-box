defmodule Homelab.CuratedStack do
  @moduledoc """
  Installs a stack from the catalog: the apps a module with this behaviour describes, in one
  space, deployed by one release.

  An install that fails leaves nothing. Until the release starts its rows are taken back
  here, and after that by `Homelab.Deployments.FailedInstall`.
  """

  require Logger

  import Ecto.Query
  import Homelab.Deployments.StackRows, only: [deployment!: 3, space!: 2, template!: 1]

  alias Homelab.Audit.ActivityLog, as: ActivityEntry
  alias Homelab.{Backups, Deployments, Repo, Storage, Tenants}
  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments.{Deployment, FailedInstall, Release, SpecBuilder, StackRows}
  alias Homelab.Docker.Network
  alias Homelab.Services.ActivityLog
  alias Homelab.Tenants.Tenant

  @typedoc "What an install knows that its templates do not, as the stack's `c:context/3` made it."
  @type context :: map()

  @doc "What the stack is called."
  @callback name() :: String.t()

  @doc "The `source` of the apps' templates."
  @callback source() :: String.t()

  @doc "Every role, in the order they are deployed. The release belongs to the last one."
  @callback all() :: [atom()]

  @doc "The attributes of the role's app template, which every install shares."
  @callback template(role :: atom()) :: map()

  @doc "What the other callbacks are given, from the answers and the rows made so far."
  @callback context(opts :: map(), Tenant.t(), %{atom() => AppTemplate.t()}) :: context()

  @doc "The attributes of the role's deployment, besides its space and template."
  @callback deployment(role :: atom(), context()) :: map()

  @doc "The role's variables that can be read in the UI."
  @callback env(role :: atom(), context()) :: %{String.t() => String.t()}

  @doc "The role's variables that are masked in the UI."
  @callback secrets(role :: atom(), context()) :: %{String.t() => String.t()}

  @doc "The role's mounts that are left out of backups."
  @callback not_backed_up(role :: atom(), context()) :: [String.t()]

  @doc """
  Stores what the stack keeps besides its apps, in the install's transaction, which
  `Homelab.Repo.rollback/1` ends.
  """
  @callback created!(%{atom() => Deployment.t()}, context()) :: :ok

  @doc """
  What its release needs besides the apps, from their deployments by role: the `:set_up`
  steps and the `:await_health_ms` of `Homelab.Deployments.deploy_release/3`.
  """
  @callback release(%{atom() => Deployment.t()}) :: keyword()

  @optional_callbacks created!: 2, release: 1

  @doc "The release that installs the stack now, or nil."
  @spec installing(module()) :: Release.t() | nil
  def installing(stack) do
    Repo.one(
      from r in Release,
        where: r.status in ^Release.active_statuses(),
        where: fragment("?->>'stack' = ?", r.plan, ^stack.source()),
        order_by: [desc: r.id],
        limit: 1,
        preload: [:steps, deployment: :tenant]
    )
  end

  @doc "Why the last install of the stack that failed did, as a sentence, or nil."
  @spec last_failure(module()) :: String.t() | nil
  def last_failure(stack) do
    Repo.one(
      from a in ActivityEntry,
        where: fragment("?->>'stack' = ?", a.metadata, ^stack.source()),
        order_by: [desc: a.inserted_at],
        limit: 1,
        select: fragment("?->>'message'", a.metadata)
    )
  end

  @doc "The spaces that have the stack."
  @spec spaces(module()) :: [Tenant.t()]
  def spaces(stack), do: Enum.filter(Tenants.list_active_tenants(), &installed?(stack, &1))

  @doc "The active spaces `install/2` takes."
  @spec installable_spaces(module()) :: [Tenant.t()]
  def installable_spaces(stack),
    do: Enum.reject(Tenants.list_active_tenants(), &installed?(stack, &1))

  defp installed?(stack, tenant), do: StackRows.apps_from?(tenant, stack.source())

  @doc """
  Creates the stack's apps and starts the release that deploys them. The `space` in `opts`
  is the id of an existing one, or the attributes of one to create, and `plan`, if there is
  one, goes into the release's plan. The rest is the stack's.

  Refused with `{:error, :stack_in_space}` in a space that has it, and with
  `{:error, {:volumes_exist, names}}` where an earlier one's volumes are: they would be
  deleted with an install that fails.
  """
  @spec install(module(), %{required(:space) => integer() | map(), optional(atom()) => term()}) ::
          {:ok, %{space: Tenant.t(), release: Release.t()}} | {:error, term()}
  def install(stack, opts) do
    with {:ok, made} <- create(stack, opts),
         {:ok, release} <- deploy(stack, made, Map.get(opts, :plan, %{})) do
      for %{id: id} <- made.deployments, do: Backups.announce_deployment_change(id)
      ActivityLog.info("deploy", "Installing #{stack.name()} in #{made.space.name}")
      {:ok, %{space: made.space, release: release}}
    end
  end

  defp create(stack, opts) do
    Repo.transaction(fn ->
      {space, created_space} =
        space!(opts.space, &if(installed?(stack, &1), do: {:error, :stack_in_space}, else: :ok))

      templates = Map.new(stack.all(), &{&1, template!(stack.template(&1))})
      context = stack.context(opts, space, templates)

      deployments =
        for role <- stack.all(), do: app!(stack, role, space, templates[role], context)

      if Code.ensure_loaded?(stack) and function_exported?(stack, :created!, 2),
        do: :ok = stack.created!(Map.new(Enum.zip(stack.all(), deployments)), context)

      %{space: space, created_space: created_space, deployments: deployments}
    end)
  end

  defp app!(stack, role, space, template, context) do
    # The template is shared, and an install in another space can move it to a new version.
    attrs =
      role
      |> stack.deployment(context)
      |> Map.merge(%{
        tenant_id: space.id,
        app_template_id: template.id,
        image_override: template.image
      })

    deployment =
      attrs
      |> deployment!(stack.env(role, context), stack.secrets(role, context))
      |> Deployments.with_associations()

    :ok = Backups.leave_out(deployment, stack.not_backed_up(role, context))
    deployment
  end

  defp deploy(stack, made, plan) do
    volumes = volumes(made.deployments)

    with :ok <- none_exist(volumes),
         {:ok, network} <- ensure_network(made),
         plan = Map.merge(plan, FailedInstall.plan(volumes, made.created_space, network)),
         {:ok, release} <- start(stack, made, Map.put(plan, "stack", stack.source())) do
      {:ok, release}
    else
      {:error, reason} ->
        discard(made)
        {:error, reason}
    end
  end

  # Returns the name of the space's network when it goes with the space if the install fails:
  # when both were made for it.
  defp ensure_network(%{space: space, created_space: created}) do
    name = SpecBuilder.tenant_network(space)

    with {:ok, there?} <- Network.exists?(name),
         :ok <- Network.ensure_for_workload(name),
         do: {:ok, if(created && not there?, do: name)}
  end

  defp start(stack, %{deployments: deployments}, plan) do
    {companions, [app]} = Enum.split(deployments, -1)
    opts = [plan: plan] ++ extras(stack, deployments)

    with {:error, reason} <- Deployments.deploy_release(app, companions, opts) do
      with {:error, problem} <- FailedInstall.delete_network(plan["network"]),
           do: Logger.error("#{plan["network"]} was not deleted: #{inspect(problem)}")

      {:error, reason}
    end
  end

  defp extras(stack, deployments) do
    Code.ensure_loaded!(stack)

    if function_exported?(stack, :release, 1),
      do: stack.all() |> Enum.zip(deployments) |> Map.new() |> stack.release(),
      else: []
  end

  defp volumes(deployments) do
    Enum.uniq(
      for deployment <- deployments,
          %{type: "volume", source: name} <- SpecBuilder.volumes(deployment),
          do: name
    )
  end

  defp none_exist(volumes) do
    with {:ok, names} <- Storage.volume_names() do
      case Enum.filter(volumes, &(&1 in names)) do
        [] -> :ok
        existing -> {:error, {:volumes_exist, existing}}
      end
    end
  end

  defp discard(made) do
    ids = Enum.map(made.deployments, & &1.id)

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.delete_all(from d in Deployment, where: d.id in ^ids)
        if made.created_space, do: Repo.delete!(made.created_space)
      end)

    :ok
  end
end
