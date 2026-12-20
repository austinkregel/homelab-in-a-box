defmodule Homelab.Observability.Stacks do
  @moduledoc """
  The observability stack HIAB installs, or links, and sends to.

  `install/1` creates the ten apps (`Homelab.Observability.StackRoles`) in one space and
  deploys them in one release. `link/1` makes a stack of apps that are there already and
  adds or replaces the others. HIAB starts sending to a stack when it next starts
  (`Homelab.Observability.StackExport`), because the OpenTelemetry SDK is configured once,
  before it runs.

  While the stack is enabled, every app is deployed with its space and app named on its
  log lines (`label_log_lines/1`), and Traefik is on the stack's network to be scraped
  (`scrape_networks/0`).

  The configuration of each app HIAB made is in a volume of its own. HIAB writes it when
  the stack is installed and again whenever HIAB starts, so a new version of HIAB brings
  its own. Its alert rules are only in it while HIAB sends what they are evaluated on.

  `disable/0` and `unlink/0` stop using the stack and leave its apps as they are.
  """

  import Ecto.Query

  alias Homelab.{
    Backups,
    Deployments,
    Infrastructure,
    Observability,
    Repo,
    SelfContainer,
    Tenants
  }

  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments.{Access, Deployment, SpecBuilder}
  alias Homelab.Docker.{Client, HelperContainer, Network}
  alias Homelab.Observability.{LinkedGrafana, Stack, StackCheck, StackMember, StackRoles}
  alias Homelab.Services.ActivityLog

  @signals [:traces, :metrics, :logs]

  @typedoc """
    * `space` - the id of an existing space, or the attributes of one to create
    * `retention_days` - how long metrics, logs and traces are kept
    * `grafana_domain` - the address to open Grafana at, or nil for none
    * `linked_by` - the user installing it, or nil
  """
  @type install_opts :: %{
          required(:space) => integer() | map(),
          required(:retention_days) => pos_integer(),
          optional(:grafana_domain) => String.t() | nil,
          optional(:linked_by) => Homelab.Accounts.User.t() | nil
        }

  @typedoc """
  Which app plays a role:

    * `:own` - HIAB's, made when the space has none from an earlier stack
    * `{:own, replacing: id}` - HIAB's, and the app with that deployment id is deleted
    * `{:use, id}` - the app with that deployment id, as it is
  """
  @type part :: :own | {:own, [replacing: integer()]} | {:use, integer()}

  @typedoc """
    * `space` - the id of the space the apps are in
    * `parts` - the app for each role. A role that is not in it is left out
    * `retention_days` - how long the stores HIAB makes keep data, needed when it makes one
    * the rest - see `t:install_opts/0`
  """
  @type link_opts :: %{
          required(:space) => integer(),
          required(:parts) => %{atom() => part()},
          optional(:retention_days) => pos_integer() | nil,
          optional(:grafana_domain) => String.t() | nil,
          optional(:linked_by) => Homelab.Accounts.User.t() | nil
        }

  @doc "The stack with its members and their deployments, or nil."
  @spec get() :: Stack.t() | nil
  def get do
    Stack
    |> Repo.one()
    |> Repo.preload([:tenant, :linked_by, members: [deployment: [:tenant, :app_template]]])
  end

  @doc "The active spaces `install/1` takes."
  @spec installable_spaces() :: [Tenants.Tenant.t()]
  def installable_spaces,
    do: Enum.reject(Tenants.list_active_tenants(), &stack_apps?/1)

  @doc """
  Whether the configuration last written for `member` is the one this version of HIAB would
  write now.
  """
  @spec config_current?(Stack.t(), StackMember.t()) :: boolean()
  def config_current?(%Stack{} = stack, %StackMember{role: role} = member) do
    hosts = hosts(stack)

    sources_present(role, hosts) == :ok and
      member.config_digest == digest(StackRoles.files(role, hosts, received(stack)))
  end

  @doc """
  Adds `:log_labels` to an app's `spec` while the stack is enabled: which of its labels
  every line of its log carries, so the stack can tell whose it is. Every path that deploys
  an app passes its spec through here, and the drivers read the labels through
  `Homelab.Docker.LogConfig`.
  """
  @spec label_log_lines(map()) :: map()
  def label_log_lines(spec),
    do: if(enabled?(), do: Map.put(spec, :log_labels, StackRoles.log_labels()), else: spec)

  defp enabled?, do: Repo.exists?(where(Stack, enabled: true))

  @doc "The networks Traefik has to be on for the stack to scrape it."
  @spec scrape_networks() :: [String.t()]
  def scrape_networks do
    from(s in Stack,
      join: m in assoc(s, :members),
      join: t in assoc(s, :tenant),
      where: s.enabled and m.role == :scraper,
      select: t
    )
    |> Repo.all()
    |> Enum.map(&SpecBuilder.tenant_network/1)
  end

  @doc """
  Where HIAB sends each signal, in the form `Homelab.Observability.start/1` takes. A
  signal whose app is not in the stack any more has no endpoint.
  """
  @spec endpoints(Stack.t()) :: Homelab.Observability.config()
  def endpoints(%Stack{} = stack) do
    hosts = hosts(stack)

    Map.new(@signals, fn signal ->
      {role, path} = StackRoles.ingest(signal)
      host = hosts[role]
      {signal, host && "http://#{host}:#{StackRoles.port(role)}#{path}"}
    end)
  end

  @doc "The name each member answers to on the space's network, by role."
  @spec hosts(Stack.t()) :: %{atom() => String.t()}
  def hosts(%Stack{members: members}) do
    Map.new(members, fn %{role: role, deployment: deployment} ->
      {role, SpecBuilder.service_name(deployment.tenant, deployment.app_template)}
    end)
  end

  # The signals HIAB has been sending to the stack since it started.
  defp received(stack) do
    sent = Observability.current()
    for {signal, url} <- endpoints(stack), is_binary(url), sent[signal] == url, do: signal
  end

  @doc """
  Where HIAB sends after its next start: to the endpoints of the environment when it has
  any, else to `stack` while it is enabled.
  """
  @spec next_config(Stack.t() | nil) :: Observability.config()
  def next_config(stack) do
    env = Observability.config_from_env()

    case stack do
      %Stack{enabled: true} -> if Observability.enabled?(env), do: env, else: endpoints(stack)
      _ -> env
    end
  end

  @doc """
  Has HIAB send to the stack from its next start, and collect the log of every app deployed
  from now on.

  When HIAB has not restarted since `disable/0` it still sends to the stack, and goes back
  to it: it joins the network again and its alert rules are put back.

  All of it is tried. Returns `:ok`, or `{:error, reasons}` with what did not work.
  """
  @spec enable() :: :ok | {:error, [term()] | :no_stack}
  def enable do
    with {:ok, stack} <- fetch() do
      stack |> Ecto.Changeset.change(enabled: true) |> Repo.update!()
      ActivityLog.info("observability", "HIAB uses the observability stack from its next start")
      outcome([Infrastructure.sync_traefik_tenant_networks() | go_back(stack, received(stack))])
    end
  end

  defp go_back(_stack, []), do: []

  defp go_back(stack, received) do
    [
      SelfContainer.join(SpecBuilder.tenant_network(stack.tenant))
      | write_rules(stack, hosts(stack), received)
    ]
  end

  @doc """
  Stops using the stack: no app's log is labelled for it from its next deploy on, Traefik
  and HIAB leave its network, and HIAB's alert rules are taken out of vmalert. HIAB sends
  to it until it restarts.

  All of it is tried. Returns `:ok`, or `{:error, reasons}` with what did not work.
  """
  @spec disable() :: :ok | {:error, [term()] | :no_stack}
  def disable do
    with {:ok, stack} <- fetch() do
      stack |> Ecto.Changeset.change(enabled: false) |> Repo.update!()
      ActivityLog.info("observability", "HIAB stopped using the observability stack")

      outcome(
        write_rules(stack, %{}, []) ++
          [
            Infrastructure.sync_traefik_tenant_networks(),
            SelfContainer.leave(SpecBuilder.tenant_network(stack.tenant))
          ]
      )
    end
  end

  defp write_rules(stack, hosts, received) do
    for %{role: :rules} = member <- stack.members, do: write_config(member, hosts, received)
  end

  defp outcome(results) do
    case for {:error, reason} <- results, do: reason do
      [] -> :ok
      reasons -> {:error, reasons}
    end
  end

  @doc """
  Forgets the stack, after `disable/0`. Its apps and their data stay where they are. When
  disabling fails the stack is kept, disabled, so that unlinking it can be tried again.
  """
  @spec unlink() :: :ok | {:error, [term()] | :no_stack}
  def unlink do
    with {:ok, stack} <- fetch(),
         :ok <- disable() do
      Repo.delete!(stack)
      ActivityLog.info("observability", "Unlinked the stack in #{stack.tenant.name}")
      :ok
    end
  end

  defp fetch do
    case get() do
      nil -> {:error, :no_stack}
      stack -> {:ok, stack}
    end
  end

  @doc """
  Installs the stack: creates its apps, writes their configuration and deploys them.

  Returns the stack and the release deploying it. Refused with `{:error, :stack_exists}`
  while there is one, and with `{:error, :stack_apps_in_space}` in a space that has the
  apps of an unlinked one. When the configuration cannot be written or the release cannot
  be planned, what was created is removed again and the reason is returned.
  """
  @spec install(install_opts()) ::
          {:ok, %{stack: Stack.t(), release: Homelab.Deployments.Release.t()}} | {:error, term()}
  def install(opts) do
    with {:ok, docker_root} <- docker_root(),
         {:ok, made} <- create(opts, docker_root, &refuse_installed/1),
         {:ok, release} <- bring_up(made) do
      announce(made.stack)

      ActivityLog.info(
        "observability",
        "Installing the observability stack in #{made.stack.tenant.name}"
      )

      {:ok, %{stack: get(), release: release}}
    end
  end

  @doc """
  Makes a stack of apps that are in a space already and ones HIAB adds, in place of the
  stack there is, if any.

  An app somebody else set up is first asked whether HIAB can use it
  (`Homelab.Observability.StackCheck`). It keeps its settings and its data; only a Grafana
  is given HIAB's data sources (`Homelab.Observability.LinkedGrafana`). An app HIAB made for
  an earlier stack in the space is used again, with what it stored.

  An app that is replaced is deleted with its volumes by the release, once the ones taking
  its place are up, and they answer to its names on the network.

  Returns the stack, the release, or nil for that when every app runs already as it should,
  and `problems` with what of the previous stack could not be put right. When it cannot be
  linked, the previous stack and every app are as they were.
  """
  @spec link(link_opts()) ::
          {:ok,
           %{
             stack: Stack.t(),
             release: Homelab.Deployments.Release.t() | nil,
             problems: [term()]
           }}
          | {:error, term()}
  def link(%{parts: parts} = opts) do
    previous = get()

    with {:ok, tenant} <- linked_space(opts.space),
         {:ok, used} <- used_apps(parts, tenant),
         {:ok, joined?} <- StackCheck.run(tenant, used, Map.keys(parts)),
         {:ok, stack, release} <- make(opts, tenant, joined?) do
      announce(stack)
      ActivityLog.info("observability", "Linked the observability stack in #{tenant.name}")
      {:ok, %{stack: get(), release: release, problems: settle_previous(previous, stack)}}
    end
  end

  # HIAB goes off the network it was put on to ask the apps when nothing comes of it.
  defp make(opts, tenant, joined?) do
    with {:ok, docker_root} <- docker_root(),
         {:ok, made} <- create(opts, docker_root, fn _tenant -> :ok end),
         {:ok, release} <- bring_up(made) do
      {:ok, made.stack, release}
    else
      {:error, reason} -> with :ok <- undo_join(tenant, joined?), do: {:error, reason}
    end
  end

  defp undo_join(_tenant, false), do: :ok
  defp undo_join(tenant, true), do: leave(tenant)

  defp leave(tenant), do: SelfContainer.leave(SpecBuilder.tenant_network(tenant))

  defp linked_space(id) do
    with {:error, :not_found} <- Tenants.get_tenant(id), do: {:error, :space_not_found}
  end

  # The apps somebody else set up that HIAB is to use, by role.
  defp used_apps(parts, tenant) do
    ids = for {role, {:use, id}} <- parts, into: %{}, do: {role, id}
    found = apps(tenant, Map.values(ids))

    case Enum.reject(ids, fn {_role, id} -> is_map_key(found, id) end) do
      [] -> {:ok, Map.new(ids, fn {role, id} -> {role, found[id]} end)}
      _missing -> {:error, :app_not_found}
    end
  end

  defp apps(tenant, ids) do
    from(d in Deployment, where: d.tenant_id == ^tenant.id and d.id in ^ids)
    |> Repo.all()
    |> Repo.preload([:tenant, :app_template])
    |> Map.new(&{&1.id, &1})
  end

  # What was in use before and is not any more.
  defp settle_previous(nil, _stack), do: []

  defp settle_previous(previous, stack) do
    in_use = MapSet.new(stack.members, & &1.deployment_id)

    # The members' rows went with the stack, so there is no digest to record.
    rules =
      for %{role: :rules, deployment: deployment, deployment_id: id} <- previous.members,
          not MapSet.member?(in_use, id),
          do: write_files(:rules, deployment, StackRoles.files(:rules, %{}, []))

    left =
      if previous.tenant_id == stack.tenant_id,
        do: [],
        else: [leave(previous.tenant)]

    for {:error, reason} <- rules ++ left, do: reason
  end

  defp docker_root do
    case Client.get("/info") do
      {:ok, %{"DockerRootDir" => "/" <> _ = root}} -> {:ok, root}
      {:ok, _info} -> {:error, :docker_root_unknown}
      {:error, reason} -> {:error, {:docker_unreachable, reason}}
    end
  end

  # The rows of a stack and of what it is made of, and how to take them back:
  #
  #   * `created` - the deployments it added
  #   * `changed` - the ones it changed, with what they said before
  #   * `deploy` - the ones a release has to deploy
  #   * `replaced` - the ones that release deletes
  #   * `mounted` - the paths a volume of HIAB's was added at, by deployment
  #   * `previous` - the rows of the stack there was
  defp create(opts, docker_root, check_space) do
    parts = Map.get(opts, :parts) || Map.new(StackRoles.all(), &{&1, :own})

    Repo.transaction(fn ->
      previous = take_previous(opts)
      {tenant, created_space} = space!(opts.space, check_space)

      stack =
        %Stack{tenant_id: tenant.id, linked_by_id: opts[:linked_by] && opts[:linked_by].id}
        |> Stack.changeset(%{retention_days: opts[:retention_days]})
        |> insert!()

      chosen = for role <- StackRoles.all(), part = parts[role], do: choose!(role, part, tenant)

      context = %{
        hosts: Map.new(chosen, &{&1.role, SpecBuilder.service_name(tenant, &1.template)}),
        retention_days: stack.retention_days,
        docker_root: docker_root,
        grafana_domain: opts[:grafana_domain]
      }

      done = for part <- chosen, do: part!(part, tenant, context)
      add_members!(stack, done, digests(previous))

      Map.merge(what_changed(done), %{
        stack: get(),
        created_space: created_space,
        previous: previous,
        replaced: for(%{replaces: %{} = replaced} <- chosen, do: replaced)
      })
    end)
  end

  defp add_members!(stack, done, digests) do
    for %{role: role, deployment: %{id: id}} <- done do
      %StackMember{stack_id: stack.id, deployment_id: id}
      |> StackMember.changeset(%{role: role, config_digest: digests[id]})
      |> insert!()
    end
  end

  defp what_changed(done) do
    %{
      created: for(%{change: :created, deployment: d} <- done, do: d.id),
      changed: for(%{before: %{} = before, deployment: d} <- done, do: {d.id, before}),
      deploy: for(%{deploy?: true, deployment: d} <- done, do: d.id),
      mounted: for(%{mounted: [_ | _] = paths, deployment: d} <- done, do: {d.id, paths})
    }
  end

  # A stack whose apps have all been deleted is nothing to keep. Any other is put aside for
  # the one that takes its place, and an install does not take one's place.
  defp take_previous(opts) do
    case get() do
      nil ->
        nil

      %Stack{members: [_ | _]} when not is_map_key(opts, :parts) ->
        Repo.rollback(:stack_exists)

      stack ->
        Repo.delete!(stack)
        if stack.members != [], do: stack
    end
  end

  # What was last written to each app goes with the app into the next stack.
  defp digests(nil), do: %{}
  defp digests(stack), do: Map.new(stack.members, &{&1.deployment_id, &1.config_digest})

  # The app that plays a role: the one that is there, or the template to make it from.
  defp choose!(role, {:use, id}, tenant) do
    deployment = app!(tenant, id)

    %{
      role: role,
      template: deployment.app_template,
      deployment: deployment,
      replaces: nil,
      own?: false
    }
  end

  defp choose!(role, :own, tenant), do: own!(role, tenant, nil)

  # HIAB's own app is the one that takes the place of another, never the one replaced.
  defp choose!(role, {:own, replacing: id}, tenant) do
    replaced = app!(tenant, id)
    if own?(replaced), do: Repo.rollback({:made_by_hiab, replaced.id})
    own!(role, tenant, replaced)
  end

  # An app HIAB made earlier keeps the image it runs: its template changes for a new one.
  defp own!(role, tenant, replaces) do
    existing = own_app(tenant, role)
    template = if existing, do: existing.app_template, else: template!(role)
    %{role: role, template: template, deployment: existing, replaces: replaces, own?: true}
  end

  defp app!(tenant, id) do
    case apps(tenant, [id]) do
      %{^id => deployment} -> deployment
      _ -> Repo.rollback(:app_not_found)
    end
  end

  @doc "The app HIAB made for `role` in the space, for this stack or an earlier one, or nil."
  @spec own_app(Tenants.Tenant.t(), atom()) :: Deployment.t() | nil
  def own_app(tenant, role) do
    from(d in Deployment,
      join: t in assoc(d, :app_template),
      where:
        d.tenant_id == ^tenant.id and t.source == ^StackRoles.source() and
          t.source_id == ^to_string(role)
    )
    |> Repo.one()
    |> Repo.preload([:tenant, :app_template])
  end

  defp part!(%{deployment: nil} = part, tenant, context) do
    %{role: role, template: template, replaces: replaces} = part

    attrs =
      role
      |> StackRoles.deployment(context)
      |> Map.merge(%{tenant_id: tenant.id, app_template_id: template.id})
      |> Map.merge(names(nil, replaces))

    deployment = insert!(Deployment.changeset(%Deployment{}, attrs))

    # HIAB writes the configuration again whenever it starts, and the host's folders are
    # only read: neither is this app's data.
    :ok =
      Backups.leave_out(
        deployment,
        for(%{"read_only" => true} = v <- attrs.volumes_override, do: v["container_path"])
      )

    %{role: role, deployment: deployment, change: :created, deploy?: true}
  end

  defp part!(%{own?: true, deployment: deployment} = part, _tenant, context) do
    command = StackRoles.point_at(deployment.command_override, part.role, context.hosts)

    attrs =
      if command == deployment.command_override, do: %{}, else: %{command_override: command}

    changed = change!(part.role, deployment, Map.merge(attrs, names(deployment, part.replaces)))
    never_ran? = is_nil(deployment.external_id)
    %{changed | deploy?: changed.deploy? or never_ran? or part.replaces != nil}
  end

  defp part!(%{role: :dashboards, deployment: deployment}, _tenant, _context) do
    case LinkedGrafana.changes(deployment) do
      {:ok, %{volumes_override: _} = attrs} ->
        :dashboards
        |> change!(deployment, attrs)
        |> Map.put(:mounted, [LinkedGrafana.folder(deployment)])

      {:ok, attrs} ->
        change!(:dashboards, deployment, attrs)

      {:error, reason} ->
        Repo.rollback({:grafana, reason})
    end
  end

  defp part!(%{role: role, deployment: deployment}, _tenant, _context),
    do: change!(role, deployment, %{})

  defp change!(role, deployment, attrs) when attrs == %{},
    do: %{role: role, deployment: deployment, deploy?: false}

  defp change!(role, deployment, attrs) do
    before = Map.take(deployment, Map.keys(attrs))
    changed = deployment |> Deployment.changeset(attrs) |> Repo.update() |> value!()
    %{role: role, deployment: changed, before: before, deploy?: true}
  end

  # The names a replaced app answered to on the network, for the one in its place: other
  # apps may be sending to them.
  defp names(_deployment, nil), do: %{}

  defp names(deployment, replaced) do
    taken = [SpecBuilder.service_name(replaced.tenant, replaced.app_template)]
    own = if deployment, do: Access.effective_network_aliases(deployment), else: []
    aliases = Enum.uniq(own ++ taken ++ Access.effective_network_aliases(replaced))
    %{network_aliases_override: aliases}
  end

  defp refuse_installed(tenant),
    do: if(stack_apps?(tenant), do: {:error, :stack_apps_in_space}, else: :ok)

  defp space!(id, check) when is_integer(id) do
    with {:ok, tenant} <- Tenants.get_tenant(id),
         :ok <- check.(tenant) do
      {tenant, nil}
    else
      {:error, :not_found} -> Repo.rollback(:space_not_found)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp space!(attrs, _check) when is_map(attrs) do
    case Tenants.create_tenant(attrs) do
      {:ok, tenant} -> {tenant, tenant}
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  # The apps of an unlinked stack stay in their space, and a second set there would have
  # the same container names.
  defp stack_apps?(tenant) do
    Repo.exists?(
      from d in Deployment,
        join: t in assoc(d, :app_template),
        where: d.tenant_id == ^tenant.id and t.source == ^StackRoles.source()
    )
  end

  # One template per role, reused by a later install.
  defp template!(role) do
    attrs = StackRoles.template(role)

    case Repo.get_by(AppTemplate, source: attrs.source, source_id: attrs.source_id) do
      nil ->
        insert!(AppTemplate.changeset(%AppTemplate{}, %{attrs | slug: free_slug(attrs.slug)}))

      template ->
        template
        |> AppTemplate.changeset(Map.delete(attrs, :slug))
        |> Repo.update()
        |> value!()
    end
  end

  # Slugs are unique across every source, and an app like Grafana may well be there already.
  defp free_slug(slug) do
    taken = MapSet.new(Repo.all(from t in AppTemplate, select: t.slug))

    [slug]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{slug}-#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  defp insert!(changeset), do: changeset |> Repo.insert() |> value!()

  defp value!({:ok, record}), do: record
  defp value!({:error, changeset}), do: Repo.rollback(changeset)

  # The network is ensured first because Traefik joins it at the start of the release,
  # before any container has brought it up.
  defp bring_up(%{stack: stack} = made) do
    with :ok <- Network.ensure_for_workload(SpecBuilder.tenant_network(stack.tenant)),
         :ok <- write_all(stack, made.deploy),
         {:ok, release} <- deploy(made) do
      # HIAB writes what is in it, so it is not the app's data.
      for {id, paths} <- made.mounted,
          do: :ok = Backups.leave_out(Deployments.get_deployment!(id), paths)

      {:ok, release}
    else
      {:error, reason} ->
        discard(made)
        {:error, reason}
    end
  end

  # With nothing to deploy there is no release, and Traefik joins the network here.
  defp deploy(%{deploy: []}) do
    with :ok <- Infrastructure.sync_traefik_tenant_networks(), do: {:ok, nil}
  end

  defp deploy(%{stack: stack, deploy: ids, replaced: replaced}) do
    deployments = for %{deployment: %{id: id} = d} <- in_order(stack), id in ids, do: d
    {companions, [app]} = Enum.split(deployments, -1)
    Deployments.deploy_release(app, companions, replacing: replaced)
  end

  defp in_order(stack),
    do:
      Enum.sort_by(stack.members, fn m -> Enum.find_index(StackRoles.all(), &(&1 == m.role)) end)

  # An app the release does not deploy is running, and may have to restart to take its new
  # configuration up.
  defp write_all(stack, deploying) do
    Enum.reduce_while(configured(stack), :ok, fn member, :ok ->
      written =
        if member.deployment_id in deploying,
          do: write_config(member, hosts(stack), received(stack)),
          else: refresh_member(member, hosts(stack), received(stack))

      case written do
        {:error, reason} -> {:halt, {:error, reason}}
        _written -> {:cont, :ok}
      end
    end)
  end

  # HIAB writes the configuration of the apps it made, and adds its data sources to any
  # Grafana.
  defp configured(%Stack{members: members}) do
    Enum.filter(
      members,
      &(StackRoles.config_path(&1.role) != nil and (own?(&1.deployment) or &1.role == :dashboards))
    )
  end

  @doc "Whether HIAB made this app, rather than it being there before the stack."
  @spec own?(Deployment.t()) :: boolean()
  def own?(%Deployment{app_template: template}), do: template.source == StackRoles.source()

  defp announce(stack),
    do: for(m <- stack.members, do: Backups.announce_deployment_change(m.deployment_id))

  # Nothing was deployed, so there are only rows to take back, and the configuration of the
  # apps that are in the previous stack too.
  defp discard(%{stack: stack, previous: previous} = made) do
    {:ok, _} =
      Repo.transaction(fn ->
        Repo.delete!(stack)
        Repo.delete_all(from d in Deployment, where: d.id in ^made.created)

        for {id, before} <- made.changed do
          Deployment
          |> Repo.get!(id)
          |> Ecto.Changeset.change(before)
          |> Repo.update!()
        end

        if made.created_space, do: Repo.delete!(made.created_space)
        if previous, do: put_back(previous)
      end)

    if previous, do: log_failures(refresh_config())
    :ok
  end

  defp put_back(stack) do
    Repo.insert_all(Stack, [Map.take(stack, Stack.__schema__(:fields))])

    Repo.insert_all(
      StackMember,
      Enum.map(stack.members, &Map.take(&1, StackMember.__schema__(:fields)))
    )
  end

  defp log_failures(:ok), do: :ok

  defp log_failures({:error, failures}) do
    for {%{deployment: deployment}, reason} <- failures do
      ActivityLog.error(
        "observability",
        "The configuration of #{deployment.app_template.name} was not put back: " <>
          inspect(reason)
      )
    end
  end

  @doc """
  Writes every member's configuration, and restarts the ones that only read theirs at
  start, when it changed.

  Every member is tried. Returns `:ok`, or `{:error, failures}` with `{member, reason}` for
  each whose configuration could not be written. One that reads from an app that has been
  deleted keeps the configuration it has, with the reason `{:apps_deleted, roles}`.
  """
  @spec refresh_config() :: :ok | {:error, [{StackMember.t(), term()}]}
  def refresh_config do
    case get() do
      %Stack{enabled: true} = stack -> refresh(stack)
      _ -> :ok
    end
  end

  defp refresh(stack) do
    hosts = hosts(stack)
    received = received(stack)

    failures =
      for member <- configured(stack),
          {:error, reason} <- [refresh_member(member, hosts, received)],
          do: {member, reason}

    if failures == [], do: :ok, else: {:error, failures}
  end

  defp sources_present(role, hosts) do
    case Enum.reject(StackRoles.reads_from(role), &is_map_key(hosts, &1)) do
      [] -> :ok
      deleted -> {:error, {:apps_deleted, deleted}}
    end
  end

  defp refresh_member(%{role: role, deployment: deployment} = member, hosts, received) do
    with :ok <- sources_present(role, hosts),
         {:ok, :changed} <- write_config(member, hosts, received),
         true <- StackRoles.restart_on_change?(role) and is_binary(deployment.external_id),
         {:ok, _} <- Deployments.restart_deployment(deployment) do
      :ok
    else
      {:ok, :unchanged} -> :ok
      false -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Always written, so a volume that was emptied or recreated is put right. Whether the
  # contents are new is told by their digest, which is recorded only once they are there.
  defp write_config(%{role: role, deployment: deployment} = member, hosts, received) do
    files = StackRoles.files(role, hosts, received)
    digest = digest(files)

    with :ok <- write_files(role, deployment, files) do
      if member.config_digest == digest do
        {:ok, :unchanged}
      else
        member |> Ecto.Changeset.change(config_digest: digest) |> Repo.update!()
        {:ok, :changed}
      end
    end
  end

  defp digest(files),
    do: :sha256 |> :crypto.hash(:erlang.term_to_binary(files)) |> Base.encode16(case: :lower)

  defp write_files(role, deployment, files) do
    if own?(deployment) do
      with {:ok, mount} <- config_mount(role, deployment), do: put_files(mount, files)
    else
      LinkedGrafana.write(deployment, files)
    end
  end

  defp config_mount(role, deployment) do
    path = StackRoles.config_path(role)

    case Enum.find(SpecBuilder.volumes(deployment), &(&1.target == path)) do
      nil -> {:error, {:config_not_mounted, path}}
      mount -> {:ok, %{"Type" => mount.type, "Source" => mount.source, "Target" => "/config"}}
    end
  end

  defp put_files(mount, files) do
    with {:ok, helper} <- HelperContainer.create([mount], "observability-config") do
      written =
        HelperContainer.put_files(
          helper,
          for({path, data} <- files, do: {"config/#{path}", data})
        )

      with :ok <- HelperContainer.remove(helper), do: written
    end
  end
end
