defmodule Homelab.Observability.Stacks do
  @moduledoc """
  The observability stack HIAB installs and sends to.

  `install/1` creates the ten apps (`Homelab.Observability.StackRoles`) in one space and
  deploys them in one release. HIAB starts sending to them when it next starts
  (`Homelab.Observability.StackExport`), because the OpenTelemetry SDK is configured once,
  before it runs.

  While the stack is enabled, every app is deployed with its space and app named on its
  log lines (`label_log_lines/1`), and Traefik is on the stack's network to be scraped
  (`scrape_networks/0`).

  Each member's configuration is in a volume of its own. HIAB writes it when the stack is
  installed and again whenever HIAB starts, so a new version of HIAB brings its own. Its
  alert rules are only in it while HIAB sends what they are evaluated on.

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
  alias Homelab.Deployments.{Deployment, SpecBuilder}
  alias Homelab.Docker.{Client, HelperContainer, Network}
  alias Homelab.Observability.{Stack, StackMember, StackRoles}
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
         {:ok, %{stack: stack, created_space: created_space}} <- create(opts, docker_root) do
      case bring_up(stack) do
        {:ok, release} ->
          announce(stack)

          ActivityLog.info(
            "observability",
            "Installing the observability stack in #{stack.tenant.name}"
          )

          {:ok, %{stack: get(), release: release}}

        {:error, reason} ->
          discard(stack, created_space)
          {:error, reason}
      end
    end
  end

  defp docker_root do
    case Client.get("/info") do
      {:ok, %{"DockerRootDir" => "/" <> _ = root}} -> {:ok, root}
      {:ok, _info} -> {:error, :docker_root_unknown}
      {:error, reason} -> {:error, {:docker_unreachable, reason}}
    end
  end

  defp create(opts, docker_root) do
    Repo.transaction(fn ->
      :ok = refuse_second_stack()
      {tenant, created_space} = space!(opts.space)

      stack =
        %Stack{tenant_id: tenant.id, linked_by_id: opts[:linked_by] && opts[:linked_by].id}
        |> Stack.changeset(%{retention_days: opts.retention_days})
        |> insert!()

      templates = Map.new(StackRoles.all(), &{&1, template!(&1)})

      context = %{
        hosts:
          Map.new(templates, fn {role, t} -> {role, SpecBuilder.service_name(tenant, t)} end),
        retention_days: stack.retention_days,
        docker_root: docker_root,
        grafana_domain: opts[:grafana_domain]
      }

      for role <- StackRoles.all(), do: member!(role, stack, tenant, templates[role], context)

      %{stack: get(), created_space: created_space}
    end)
  end

  # A stack whose apps have all been deleted is nothing to keep.
  defp refuse_second_stack do
    case get() do
      nil -> :ok
      %Stack{members: []} = stack -> stack |> Repo.delete!() |> then(fn _ -> :ok end)
      %Stack{} -> Repo.rollback(:stack_exists)
    end
  end

  defp space!(id) when is_integer(id) do
    case Tenants.get_tenant(id) do
      {:ok, tenant} ->
        if stack_apps?(tenant), do: Repo.rollback(:stack_apps_in_space)
        {tenant, nil}

      {:error, :not_found} ->
        Repo.rollback(:space_not_found)
    end
  end

  defp space!(attrs) when is_map(attrs) do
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

  defp member!(role, stack, tenant, template, context) do
    attrs =
      role
      |> StackRoles.deployment(context)
      |> Map.merge(%{tenant_id: tenant.id, app_template_id: template.id})

    deployment = insert!(Deployment.changeset(%Deployment{}, attrs))

    insert!(
      StackMember.changeset(%StackMember{stack_id: stack.id, deployment_id: deployment.id}, %{
        role: role
      })
    )

    # HIAB writes the configuration again whenever it starts, and the host's folders are
    # only read: neither is this app's data.
    :ok =
      Backups.leave_out(
        deployment,
        for(%{"read_only" => true} = v <- attrs.volumes_override, do: v["container_path"])
      )
  end

  defp insert!(changeset), do: changeset |> Repo.insert() |> value!()

  defp value!({:ok, record}), do: record
  defp value!({:error, changeset}), do: Repo.rollback(changeset)

  # The network is ensured first because Traefik joins it at the start of the release,
  # before any container has brought it up.
  defp bring_up(stack) do
    with :ok <- Network.ensure_for_workload(SpecBuilder.tenant_network(stack.tenant)),
         :ok <- write_all(stack) do
      deployments =
        for role <- StackRoles.all(), do: Enum.find(stack.members, &(&1.role == role)).deployment

      {companions, [grafana]} = Enum.split(deployments, -1)
      Deployments.deploy_release(grafana, companions)
    end
  end

  defp write_all(stack) do
    Enum.reduce_while(configured(stack), :ok, fn member, :ok ->
      case write_config(member, hosts(stack), received(stack)) do
        {:ok, _change} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp configured(%Stack{members: members}),
    do: Enum.filter(members, &StackRoles.config_path(&1.role))

  defp announce(stack),
    do: for(m <- stack.members, do: Backups.announce_deployment_change(m.deployment_id))

  # Nothing was deployed, so there are only rows to take back.
  defp discard(stack, created_space) do
    {:ok, _} =
      Repo.transaction(fn ->
        Repo.delete!(stack)

        ids = Enum.map(stack.members, & &1.deployment_id)
        Repo.delete_all(from d in Deployment, where: d.id in ^ids)

        if created_space, do: Repo.delete!(created_space)
      end)

    :ok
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

    with {:ok, mount} <- config_mount(role, deployment),
         :ok <- write_files(mount, files) do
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

  defp config_mount(role, deployment) do
    path = StackRoles.config_path(role)

    case Enum.find(SpecBuilder.volumes(deployment), &(&1.target == path)) do
      nil -> {:error, {:config_not_mounted, path}}
      mount -> {:ok, %{"Type" => mount.type, "Source" => mount.source, "Target" => "/config"}}
    end
  end

  defp write_files(mount, files) do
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
