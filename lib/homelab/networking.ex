defmodule Homelab.Networking do
  @moduledoc """
  Context for managing domains, DNS zones, and DNS records.
  """

  import Ecto.Query
  require Logger
  alias Homelab.Repo
  alias Homelab.Deployments.Deployment
  alias Homelab.Networking.{Domain, DnsRecord, DnsZone, OwnedRecords, ProviderError}
  alias Homelab.Services.ActivityLog

  # --- Domains ---

  def list_domains do
    Domain
    |> preload(deployment: [:tenant, :app_template])
    |> preload(:dns_zone)
    |> Repo.all()
  end

  def list_domains_for_deployment(deployment_id) do
    Domain
    |> where(deployment_id: ^deployment_id)
    |> Repo.all()
  end

  def get_domain(id) do
    case Repo.get(Domain, id) |> Repo.preload(:deployment) do
      nil -> {:error, :not_found}
      domain -> {:ok, domain}
    end
  end

  def get_domain_by_fqdn(fqdn) do
    case Repo.get_by(Domain, fqdn: fqdn) |> Repo.preload(:deployment) do
      nil -> {:error, :not_found}
      domain -> {:ok, domain}
    end
  end

  def create_domain(attrs) do
    %Domain{}
    |> Domain.changeset(attrs)
    |> Repo.insert()
  end

  def update_domain(%Domain{} = domain, attrs) do
    domain
    |> Domain.changeset(attrs)
    |> Repo.update()
  end

  def delete_domain(%Domain{} = domain) do
    Repo.delete(domain)
  end

  def change_domain(%Domain{} = domain, attrs \\ %{}) do
    Domain.changeset(domain, attrs)
  end

  # --- DNS Zones ---

  def list_dns_zones do
    DnsZone
    |> order_by(:name)
    |> Repo.all()
    |> Repo.preload(:dns_records)
  end

  def get_dns_zone(id) do
    case Repo.get(DnsZone, id) do
      nil -> {:error, :not_found}
      zone -> {:ok, Repo.preload(zone, :dns_records)}
    end
  end

  def get_dns_zone!(id) do
    Repo.get!(DnsZone, id) |> Repo.preload(:dns_records)
  end

  def get_dns_zone_by_name(name) do
    case Repo.get_by(DnsZone, name: name) do
      nil -> {:error, :not_found}
      zone -> {:ok, Repo.preload(zone, :dns_records)}
    end
  end

  def create_dns_zone(attrs) do
    %DnsZone{}
    |> DnsZone.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Edits an existing zone. Uses `DnsZone.update_changeset/2`, which holds `name`
  immutable — the records and domains scoped to this zone all hang off that name.
  """
  def update_dns_zone(%DnsZone{} = zone, attrs) do
    zone
    |> DnsZone.update_changeset(attrs)
    |> Repo.update()
  end

  def delete_dns_zone(%DnsZone{} = zone) do
    Repo.delete(zone)
  end

  def change_dns_zone(%DnsZone{} = zone, attrs \\ %{}) do
    DnsZone.changeset(zone, attrs)
  end

  @doc """
  Syncs the zone list from the configured registrar provider.
  Creates new zones and updates existing ones with provider metadata.
  """
  def sync_zones_from_registrar do
    registrar = Homelab.Config.registrar()

    if registrar do
      case registrar.list_domains() do
        {:ok, domains} ->
          results =
            Enum.map(domains, fn d ->
              upsert_zone(%{
                name: d.name,
                provider: registrar.driver_id(),
                provider_zone_id: d.provider_zone_id,
                sync_status: :synced,
                last_synced_at: DateTime.utc_now() |> DateTime.truncate(:second)
              })
            end)

          {:ok, results}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :no_registrar_configured}
    end
  end

  defp upsert_zone(attrs) do
    case get_dns_zone_by_name(attrs.name) do
      {:ok, existing} ->
        update_dns_zone(existing, attrs)

      {:error, :not_found} ->
        create_dns_zone(attrs)
    end
  end

  # --- DNS Records ---

  def list_dns_records_for_zone(zone_id) do
    DnsRecord
    |> where(dns_zone_id: ^zone_id)
    |> order_by([:type, :name])
    |> preload(:deployment)
    |> Repo.all()
  end

  def list_dns_records_for_deployment(deployment_id) do
    DnsRecord
    |> where(deployment_id: ^deployment_id)
    |> preload(:dns_zone)
    |> Repo.all()
  end

  @doc """
  Every record row that already resolves `fqdn`, whoever wrote it.

  Deliberately NOT scoped to a deployment. The question this answers is "which of these
  rows did I not write", and the rows a caller did not write are precisely the ones
  belonging to another deployment, to an earlier release, or to nobody — so scoping by
  `deployment_id` would return an empty answer for the cases that matter.

  Decomposed into zone + record name the same way `ensure_deployment_dns_records/2`
  does, so a caller asking this before an upsert sees exactly the rows that upsert is
  about to take over.
  """
  def list_dns_records_for_fqdn(fqdn) when is_binary(fqdn) do
    zone_name = extract_zone_name(fqdn)
    record_name = extract_record_name(fqdn, zone_name)

    DnsRecord
    |> join(:inner, [r], z in assoc(r, :dns_zone))
    |> where([r, z], z.name == ^zone_name and r.name == ^record_name)
    |> preload(:dns_zone)
    |> Repo.all()
  end

  def list_dns_records_for_fqdn(_fqdn), do: []

  def get_dns_record(id) do
    case Repo.get(DnsRecord, id) do
      nil -> {:error, :not_found}
      record -> {:ok, Repo.preload(record, [:dns_zone, :deployment])}
    end
  end

  def get_dns_record!(id) do
    Repo.get!(DnsRecord, id) |> Repo.preload([:dns_zone, :deployment])
  end

  def create_dns_record(attrs) do
    %DnsRecord{}
    |> DnsRecord.changeset(attrs)
    |> Repo.insert()
  end

  def update_dns_record(%DnsRecord{} = record, attrs) do
    record
    |> DnsRecord.changeset(attrs)
    |> Repo.update()
  end

  def delete_dns_record(%DnsRecord{} = record) do
    Repo.delete(record)
  end

  def change_dns_record(%DnsRecord{} = record, attrs \\ %{}) do
    DnsRecord.changeset(record, attrs)
  end

  @doc """
  Ensures DNS records exist for every hostname a deployment answers on, across all
  configured DNS providers (public + internal).

  That is the primary `domain` AND each host in `additional_domains`. Aliases used to be
  skipped, which made a host alias only half a route: Traefik would match
  `matrix.example.com` and Let's Encrypt would issue for it, but nothing resolved the
  name, so it was reachable only for whoever had already put the record in by hand. The
  routing layer and the DNS layer disagreeing about which names exist is exactly the
  class of bug that only shows up from the outside.

  Each host is resolved to its own zone rather than the primary's, so an alias on a
  different apex lands in the right place. A host that fails is reported without stopping
  the others — a bad alias must not cost the primary domain its record.

  ## The return shape, and why a partial write is `{:ok, _}`

  Returns `{:ok, results}` where `results` is a flat list of per-record `{:ok, record}`
  and `{:error, reason}` tuples — a host whose ZONE could not be resolved contributes one
  error entry per address it would have written, so a caller sees every failure in the
  same shape whatever layer it happened at.

  A partial write is `{:ok, _}` on purpose, even though the caller will treat it as a
  failed step. `PublishDns` can only undo records whose ids it was told about, and
  collapsing to a bare `{:error, reason}` threw away the ids of everything that HAD been
  written: the primary's record was live, the step failed, and compensation saw nothing
  to delete. On the retry those rows read as pre-existing and land in `took_over`, so
  they stay permanently outside the step's ownership — an A record pointing at a
  container nobody will ever clean up. The rule is that this function never reports a
  failure in a way that loses a durable side effect.

  `{:error, reasons}` is therefore reserved for "nothing was written DESPITE being asked
  to", where there is nothing to lose. It carries EVERY reason, not just the first.

  "Nothing was ASKED for" is a different answer and is `{:ok, []}`. `detect_ip_config/0`
  returns both addresses as `nil` whenever `host_ip/0` finds none — a loopback-only or
  IPv6-only host, one with neither a route nor a usable interface — and on such a host
  there is no address to publish and nothing has gone wrong. Conflating the two
  failed those deploys outright with an empty reason list, which is its own tell: nothing
  failed, so nothing had a reason.
  """
  def ensure_deployment_dns_records(deployment, ip_config \\ %{}) do
    case deployment_hostnames(deployment) do
      [] ->
        {:ok, []}

      hosts ->
        results = Enum.flat_map(hosts, &ensure_host_dns_records(deployment, &1, ip_config))

        # `results == []` means no ADDRESS was requested, not that every write failed --
        # see the moduledoc. It is the ordinary state of a host with no routable IPv4,
        # and it must stay the no-op it has always been rather than failing the release.
        if results == [] or Enum.any?(results, &match?({:ok, _}, &1)) do
          {:ok, results}
        else
          {:error, Enum.map(results, fn {:error, reason} -> reason end)}
        end
    end
  end

  @doc """
  Every hostname a deployment answers on: the primary `domain` first, then each
  `additional_domains` host, deduped.

  Public because `PublishDns` has to scope its rollback to exactly the records it
  created, and it can only do that by reading which names it is about to publish BEFORE
  publishing them. Deriving that list separately there is how the two would drift into
  disagreeing about which names a deployment owns.

  An alias is a host the deployment ANSWERS on; a `path_prefix` on it scopes which
  requests that host serves and has no bearing on whether the name has to resolve, so
  path-scoped aliases are included like any other.

  TCP route hosts are included for the same reason, and they are the case where a missing
  record is hardest to read: the name is reached by a database client rather than a
  browser, so an absent record surfaces as a connection timeout in an application's logs
  with nothing pointing at DNS. Note a TCP-routed deployment may have no `domain` at all —
  a datastore reachable only over TCP is normal — so this list is not always led by one.
  """
  @spec deployment_hostnames(map()) :: [String.t()]
  def deployment_hostnames(deployment) do
    aliases =
      deployment
      |> Map.get(:additional_domains)
      |> List.wrap()
      |> Enum.map(& &1["host"])

    tcp_hosts =
      deployment
      |> Map.get(:tcp_routes)
      |> List.wrap()
      |> Enum.map(& &1["host"])

    [deployment.domain | aliases ++ tcp_hosts]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  # One flat list of per-record results for a single host. A zone failure is reported as
  # one error PER ADDRESS this host would have written rather than a single host-level
  # error, so the caller's accounting ("how many records did this step write, and how
  # many did it fail to?") stays a straight count over one list.
  defp ensure_host_dns_records(deployment, host, ip_config) do
    zone_name = extract_zone_name(host)
    addresses = requested_addresses(deployment, ip_config)

    case get_or_create_zone(zone_name) do
      {:ok, zone} ->
        record_name = extract_record_name(host, zone_name)

        Enum.map(addresses, fn {scope, ip} ->
          upsert_dns_record(zone, %{
            name: record_name,
            type: "A",
            value: ip,
            scope: scope,
            managed: true,
            deployment_id: deployment.id,
            dns_zone_id: zone.id
          })
        end)

      {:error, reason} ->
        Enum.map(addresses, fn _address -> {:error, reason} end)
    end
  end

  defp requested_addresses(deployment, ip_config) do
    internal = [internal: Map.get(ip_config, :internal_ip)]

    scopes =
      if Map.get(deployment, :internal_dns_only, false),
        do: internal,
        else: [{:public, Map.get(ip_config, :public_ip)} | internal]

    Enum.filter(scopes, fn {_scope, ip} -> ip end)
  end

  @doc """
  Ensures an A record for a system-level FQDN (not tied to a deployment), e.g.
  the self-hosted registry hostnames. Reuses the same zone/record upsert +
  provider push as deployment records, with a nil `deployment_id`.
  """
  def ensure_system_dns_record(fqdn, ip_config \\ %{}) when is_binary(fqdn) do
    zone_name = extract_zone_name(fqdn)

    case get_or_create_zone(zone_name) do
      {:ok, zone} ->
        record_name = extract_record_name(fqdn, zone_name)

        results =
          [
            {Map.get(ip_config, :public_ip), :public},
            {Map.get(ip_config, :internal_ip), :internal}
          ]
          |> Enum.filter(fn {ip, _scope} -> is_binary(ip) and ip != "" end)
          |> Enum.map(fn {ip, scope} ->
            upsert_dns_record(zone, %{
              name: record_name,
              type: "A",
              value: ip,
              scope: scope,
              managed: true,
              deployment_id: nil,
              dns_zone_id: zone.id
            })
          end)

        {:ok, results}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @typedoc """
  A record for `ensure_internal_records/3`. `:name` is relative to the domain, `"@"` for the
  domain itself. MX needs a `:priority`, and SRV a `:priority`, `:weight` and `:port`.
  """
  @type internal_record_spec :: %{
          required(:type) => String.t(),
          required(:name) => String.t(),
          required(:value) => String.t(),
          optional(:priority) => non_neg_integer(),
          optional(:weight) => non_neg_integer(),
          optional(:port) => non_neg_integer(),
          optional(:ttl) => pos_integer()
        }

  @doc """
  Makes `owner`'s internal records for `domain` the ones in `specs`: creates what is missing,
  publishes again what is there, and deletes what is no longer listed, at the provider first.

  `owner` names what the records belong to, such as `"mail_domain:7"`, in at most 120
  characters. Each record goes into the longest zone that `domain` is in.

  Nothing is written when there is no internal DNS provider, when it can't hold one of the
  types, when no zone fits, or when a spec is invalid. Otherwise every record is attempted,
  and one that fails keeps its row, so calling this again retries it and
  `remove_internal_records/1` cleans it up. See `Homelab.Networking.OwnedRecords`.
  """
  @spec ensure_internal_records(String.t(), String.t(), [internal_record_spec()]) ::
          {:ok, [DnsRecord.t()]}
          | {:error,
             {:internal_dns_records_failed, [{internal_record_spec() | DnsRecord.t(), term()}]}
             | :no_internal_dns_provider
             | {:unsupported_record_types, String.t(), [String.t()]}
             | {:no_dns_zone_for, String.t()}
             | {:internal_records_busy, String.t()}
             | {:owner_removed, String.t()}}
  defdelegate ensure_internal_records(owner, domain, specs), to: OwnedRecords, as: :ensure

  @doc """
  Deletes every internal record of `owner`, at the provider first. A record the provider
  refuses to delete keeps its row.
  """
  @spec remove_internal_records(String.t()) ::
          :ok
          | {:error,
             {:dns_deletion_failed, [{String.t(), String.t()}]}
             | {:internal_records_busy, String.t()}}
  defdelegate remove_internal_records(owner), to: OwnedRecords, as: :remove

  @doc """
  The owner of internal records that go with a deployment: `cleanup_deployment_dns_records/1`
  removes them, so the deployment cannot be removed while they stay.
  """
  @spec deployment_owner(integer()) :: String.t()
  def deployment_owner(deployment_id), do: "deployment:#{deployment_id}"

  @doc "What an owner is called: the app's name for one of `deployment_owner/1`."
  @spec owner_name(String.t() | nil) :: String.t() | nil
  def owner_name("deployment:" <> id = owner) do
    name =
      Repo.one(
        from d in Deployment,
          join: t in assoc(d, :app_template),
          where: d.id == ^id,
          select: t.name
      )

    name || owner
  end

  def owner_name(owner), do: owner

  @doc """
  What the internal DNS provider holds for `specs`: which of them are published, and the other
  records of their types at their names, besides those of `owner`.
  """
  @spec inspect_internal_records(String.t() | nil, String.t(), [internal_record_spec()]) ::
          {:ok, %{published: [internal_record_spec()], others: [map()]}}
          | {:error,
             {:dns_list_failed, String.t()}
             | :no_internal_dns_provider
             | {:unsupported_record_types, String.t(), [String.t()]}
             | {:no_dns_zone_for, String.t()}}
  defdelegate inspect_internal_records(owner, domain, specs), to: OwnedRecords, as: :inspect

  @doc "See `Homelab.Networking.OwnedRecords.addresses_of_others/1`."
  defdelegate addresses_of_others(host), to: OwnedRecords

  @doc """
  Removes a deployment's managed DNS records, and the internal ones that
  `deployment_owner/1` has for it, at the providers first.

  All of them or none: the caller keeps the deployment when this fails, so a record that was
  already deleted when another was refused is published again. Returns `:ok`, or
  `{:error, {:dns_deletion_failed, [{name, reason}]}}` with the refusal first and any record
  that could not be put back after it.

  A name another deployment also answers on stays published. A host shared by path has one
  record, and its row belongs to whichever deployment was released last; it is handed to the
  other one.

  A record that never reached a provider has nothing to delete there. An internal one whose
  create was sent and never answered is looked for there by all of its fields. One whose
  provider is no longer set up can't be deleted by HIAB at all, so its row goes and the
  Activity log says the record may still exist.
  """
  @spec cleanup_deployment_dns_records(integer()) ::
          :ok | {:error, {:dns_deletion_failed, [{String.t(), String.t()}]}}
  def cleanup_deployment_dns_records(deployment_id),
    do: with_owned_records(deployment_id, &clean_up(deployment_id, managed(deployment_id), &1))

  @doc "The managed records of `deployment` at names it does not answer on any more."
  @spec former_dns_records(Deployment.t()) :: [DnsRecord.t()]
  def former_dns_records(%Deployment{} = deployment) do
    hosts = deployment |> deployment_hostnames() |> Enum.map(&normalize_name/1)
    Enum.reject(managed(deployment.id), &(record_fqdn(&1) in hosts))
  end

  @doc "Removes `former_dns_records/1`, as `cleanup_deployment_dns_records/1` does."
  @spec delete_former_dns_records(Deployment.t()) ::
          :ok | {:error, {:dns_deletion_failed, [{String.t(), String.t()}]}}
  def delete_former_dns_records(%Deployment{} = deployment),
    do: clean_up(deployment.id, former_dns_records(deployment), [])

  @doc """
  Runs `fun`, which removes the deployment, records first. The internal records that go with
  it cannot be published until `fun` returns, and not after it either once the deployment is
  gone. Refused as `cleanup_deployment_dns_records/1` is while they are being published.
  """
  @spec while_removing(integer(), (-> result)) ::
          result | {:error, {:dns_deletion_failed, [{String.t(), String.t()}]}}
        when result: term()
  def while_removing(deployment_id, fun),
    do: with_owned_records(deployment_id, fn _ -> fun.() end)

  defp with_owned_records(deployment_id, fun) do
    case OwnedRecords.with_rows(deployment_owner(deployment_id), fun) do
      {:error, {:internal_records_busy, _owner}} ->
        {:error, {:dns_deletion_failed, [{"MX and SRV", "HIAB is publishing them right now"}]}}

      result ->
        result
    end
  end

  defp managed(deployment_id),
    do: deployment_id |> list_dns_records_for_deployment() |> Enum.filter(& &1.managed)

  defp clean_up(deployment_id, records, owned) do
    others = if records == [], do: %{}, else: hostnames_of_others(deployment_id)
    {shared, own} = Enum.split_with(records, &Map.has_key?(others, record_fqdn(&1)))

    with :ok <- delete_all_or_none(owned ++ own) do
      Enum.each(shared, fn record ->
        {:ok, _} = update_dns_record(record, %{deployment_id: others[record_fqdn(record)]})
      end)
    end
  end

  defp hostnames_of_others(deployment_id) do
    from(d in Deployment, where: d.id != ^deployment_id, order_by: [desc: d.id])
    |> Repo.all()
    |> Enum.flat_map(fn other ->
      for host <- deployment_hostnames(other), do: {normalize_name(host), other.id}
    end)
    |> Map.new()
  end

  defp delete_all_or_none(records) do
    records
    |> Enum.reduce_while({[], nil}, fn record, {deleted, nil} ->
      case push_record_deletion(record) do
        {:error, reason} -> {:halt, {deleted, {record, reason}}}
        :ok -> {:cont, {[record | deleted], nil}}
      end
    end)
    |> case do
      {deleted, nil} ->
        Enum.each(deleted, &delete_dns_record/1)

      {deleted, {refused, reason}} ->
        log_refused_deletion(refused, reason)
        lost = Enum.flat_map(Enum.reverse(deleted), &publish_again/1)
        {:error, {:dns_deletion_failed, [{record_fqdn(refused), reason} | lost]}}
    end
  end

  defp publish_again(%DnsRecord{provider_record_id: nil, create_sent_at: nil}), do: []

  defp publish_again(record) do
    {:ok, record} = record_sync(record, %{provider_record_id: nil})

    case push_record_to_provider(record) do
      :ok -> []
      {:error, reason} -> [{record_fqdn(record), "deleted, and not put back: #{reason}"}]
    end
  end

  @doc "What `{:dns_deletion_failed, failures}` says, as a sentence for the operator."
  @spec describe_deletion_failure([{String.t(), String.t()}]) :: String.t()
  def describe_deletion_failure(failures),
    do: Enum.map_join(failures, "; ", fn {name, reason} -> "#{name}: #{reason}" end)

  @doc """
  Removes exactly the managed records named by `record_ids`, and only those still
  belonging to `deployment_id`.

  The scoped counterpart of `cleanup_deployment_dns_records/1`, for a caller that has
  to undo the records IT wrote rather than every record a deployment holds — a release
  compensating its own `publish_dns` step, say. `managed: true` distinguishes
  homelab-written rows from operator-hand-made ones and says nothing about WHICH writer
  produced a row, so it cannot answer that question on its own.

  The `deployment_id` re-check is not redundant with the ids: between the write and the
  undo a record may legitimately have been re-pointed at another deployment, and that
  row is no longer the caller's to delete.

  Same return shape as `cleanup_deployment_dns_records/1`.
  """
  def delete_dns_records_for(record_ids, deployment_id) when is_list(record_ids) do
    DnsRecord
    |> where([r], r.id in ^record_ids and r.deployment_id == ^deployment_id and r.managed == true)
    |> preload(:dns_zone)
    |> Repo.all()
    |> delete_dns_records()
  end

  @doc """
  Deletes loaded `DnsRecord` rows, pushing each deletion to its provider FIRST.

  The order is the contract. Deleting the local row before (or regardless of) the
  provider push drops homelab's only record of a record that still exists at
  Cloudflare — an orphan nothing can ever clean up, because the `provider_record_id`
  that addresses it lived on the row just deleted. So a record whose provider push
  fails keeps its row, and the failure is RETURNED: a cleanup that could not reach the
  provider has not cleaned anything up, and a compensation built on it must not report
  success.

  Every record is attempted; one refusal does not abandon the rest. The refused ones are
  returned as `{:error, {:dns_deletion_failed, [{name, reason}]}}`.
  """
  def delete_dns_records(records) when is_list(records) do
    records
    |> Enum.reduce([], fn record, failures ->
      case push_record_deletion(record) do
        :ok ->
          delete_dns_record(record)
          failures

        {:error, reason} ->
          log_refused_deletion(record, reason)
          [{record_fqdn(record), reason} | failures]
      end
    end)
    |> case do
      [] -> :ok
      failures -> {:error, {:dns_deletion_failed, Enum.reverse(failures)}}
    end
  end

  defp log_refused_deletion(record, reason) do
    Logger.error(
      "DNS provider refused deletion of #{record.name}/#{record.type} " <>
        "(#{reason}); keeping the local row so a retry can still reach it"
    )
  end

  @doc """
  Pushes a DNS record to the appropriate external provider based on scope.
  """
  def push_record_to_provider(%DnsRecord{} = record) do
    record = Repo.preload(record, :dns_zone)
    zone = record.dns_zone

    case providers_for_scope(record.scope) do
      [] ->
        # No provider configured for this scope. The record exists locally and resolves
        # nowhere; saying so is the whole point.
        record_sync_failure(record, "no DNS provider is configured for the #{record.scope} scope")

      providers ->
        providers
        |> Enum.map(&push_to_one_provider(&1, record, zone))
        |> collect_sync_result(record)
    end
  end

  defp push_to_one_provider(provider, record, zone) do
    with :ok <- writes_type(provider, record.type),
         {:ok, %{id: id}} when not is_nil(id) <- publish(provider, record, zone) do
      {:ok, _} = record_sync(record, %{provider_record_id: id})
      :ok
    else
      {:error, reason} -> {:error, ProviderError.sentence(provider, reason)}
      _ -> {:error, ProviderError.sentence(provider, :no_record_id_returned)}
    end
  end

  # Asked before anything is requested, so an operator who picks a type the provider can't
  # hold is told that rather than whatever the first request runs into.
  defp writes_type(provider, type) do
    case Enum.member?(provider.supported_types(), type) do
      true -> :ok
      false -> {:error, {:unsupported_record_type, type}}
    end
  end

  # A stored id saves reading the provider's records.
  defp publish(provider, %DnsRecord{provider_record_id: id} = record, zone)
       when is_binary(id) and id != "" do
    case provider.update_record(zone, id, payload(record)) do
      {:error, reason} = error ->
        if unknown_id?(reason),
          do: publish_by_identity(provider, record, zone, error),
          else: error

      result ->
        result
    end
  end

  defp publish(provider, record, zone), do: publish_by_identity(provider, record, zone, nil)

  # Reads the provider's records and updates the one that is this record, or creates it when
  # none is. A list that can't be read is a failure: creating without it could write a second
  # copy of a record the provider already has.
  #
  # `refused` is the provider's answer to an update under the stored id. When a record with
  # that id is there after all, the answer was about something else and stands.
  defp publish_by_identity(provider, record, zone, refused) do
    with {:ok, records} <- list_at(provider, zone) do
      match = Enum.find(records, &publishes?(&1, record, zone))

      cond do
        refused != nil and holds_id?(records, record.provider_record_id) -> refused
        match -> provider.update_record(zone, match.id, payload(record))
        true -> create(provider, record, zone)
      end
    end
  end

  # An owner answers for exactly its own records, so a row of one says that a create is on its
  # way before it is sent. An answer that never comes, or that is not a refusal, leaves it so.
  defp create(provider, %DnsRecord{owner: nil} = record, zone),
    do: provider.create_record(zone, payload(record))

  defp create(provider, record, zone) do
    {:ok, sent} = record_sync(record, %{create_sent_at: record.create_sent_at || now()})
    answer = provider.create_record(zone, payload(record))

    if is_nil(record.create_sent_at) and refused?(answer),
      do: {:ok, _} = record_sync(sent, %{create_sent_at: nil})

    answer
  end

  defp refused?({:error, {:api_error, status, _body}}), do: status in 400..499
  defp refused?(_answer), do: false

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp list_at(provider, zone) do
    with {:error, reason} <- provider.list_records(zone), do: {:error, {:list_failed, reason}}
  end

  defp payload(record),
    do: Map.take(record, [:name, :type, :value, :ttl, :priority, :weight, :port])

  # The answers an id gets when the provider does not have it: gone, or not in the form its ids
  # take. The second is what a stored id meets after the operator changed providers, or after
  # an upgrade that gave every record a new id.
  defp unknown_id?(:unknown_record_id), do: true
  defp unknown_id?({:api_error, status, _body}), do: status in [400, 404]
  defp unknown_id?(_reason), do: false

  defp holds_id?(records, id), do: Enum.any?(records, &(to_string(&1.id) == id))

  # Every failure here used to collapse to `:ok` — an `Enum.each` with three `-> :ok`
  # discards — so an expired token, a 403 or a wrong zone id all produced "DNS record
  # created!". Now the outcome is recorded ON the row and returned to the caller, so the
  # UI can say what happened and the failure survives a page reload.
  defp collect_sync_result(results, record) do
    case Enum.filter(results, &match?({:error, _}, &1)) do
      [] ->
        {:ok, _} =
          record_sync(record, %{
            last_synced_at: now(),
            last_sync_error: nil
          })

        :ok

      errors ->
        record_sync_failure(record, Enum.map_join(errors, "; ", fn {:error, m} -> m end))
    end
  end

  # The column holds 255 characters.
  defp record_sync_failure(record, message) do
    {:ok, _} = record_sync(record, %{last_sync_error: String.slice(message, 0, 255)})
    {:error, message}
  end

  defp record_sync(record, attrs),
    do: record |> DnsRecord.sync_changeset(attrs) |> Repo.update()

  # Whether a record at the provider is the one this row publishes. An A record takes over the
  # one already at its name, so an app's address never ends up next to an old one. A name can
  # hold several MX or SRV records, and an owner asked for exactly the ones it listed, so those
  # only match a record that is the same in full.
  defp publishes?(provider_record, record, zone) do
    if record.owner != nil or record.type in ~w(MX SRV),
      do: same_record?(provider_record, record, zone),
      else: same_name_and_type?(provider_record, record, zone)
  end

  @doc "Whether a record at the provider has the name and the type of `record`, of `zone`."
  @spec same_name_and_type?(map(), DnsRecord.t(), DnsZone.t()) :: boolean()
  def same_name_and_type?(provider_record, record, zone) do
    name_in?(provider_record.name, candidate_names(record.name, zone.name)) and
      type_matches?(provider_record.type, record.type)
  end

  @doc "Whether a record at the provider is the one `record`, of `zone`, describes in full."
  @spec same_record?(map(), DnsRecord.t(), DnsZone.t()) :: boolean()
  def same_record?(provider_record, record, zone) do
    same_name_and_type?(provider_record, record, zone) and
      comparable_value(record.type, provider_record.value) ==
        comparable_value(record.type, record.value) and
      Enum.all?(
        [:priority, :weight, :port],
        &(Map.get(provider_record, &1) == Map.get(record, &1))
      )
  end

  @doc """
  What makes a record the one it is: its full name, type, value, priority, weight and port.
  Needs the record's zone loaded.
  """
  @spec dns_record_identity(DnsRecord.t()) :: tuple()
  def dns_record_identity(%DnsRecord{} = record) do
    {record_fqdn(record), record.type, comparable_value(record.type, record.value),
     record.priority, record.weight, record.port}
  end

  # The text of a TXT record is the only value whose case means something.
  defp comparable_value("TXT", value), do: value
  defp comparable_value(_type, value), do: normalize_name(value)

  @doc "A record's full name. Needs the record's zone loaded."
  @spec record_fqdn(DnsRecord.t()) :: String.t()
  def record_fqdn(%DnsRecord{name: name, dns_zone: %DnsZone{} = zone}) when name in ["@", ""],
    do: normalize_name(zone.name)

  def record_fqdn(%DnsRecord{name: name, dns_zone: %DnsZone{} = zone}),
    do: "#{normalize_name(name)}.#{normalize_name(zone.name)}"

  # A record's name is stored relative to its zone ("www", "@"), but providers
  # return FQDNs. Build the set of names a provider record could carry.
  defp candidate_names(name, zone_name) do
    MapSet.new([
      normalize_name(name),
      record_fqdn(%DnsRecord{name: name, dns_zone: %DnsZone{name: zone_name}})
    ])
  end

  defp name_in?(nil, _wanted), do: false
  defp name_in?(provider_name, wanted), do: MapSet.member?(wanted, normalize_name(provider_name))

  defp normalize_name(nil), do: nil

  defp normalize_name(name),
    do: name |> to_string() |> String.downcase() |> String.trim_trailing(".")

  defp type_matches?(nil, _wanted), do: false
  defp type_matches?(a, b), do: String.upcase(to_string(a)) == String.upcase(to_string(b))

  # `:ok` or `{:error, reason}`, the reason as a sentence.
  defp push_record_deletion(%DnsRecord{provider_record_id: id, create_sent_at: nil})
       when id in [nil, ""],
       do: :ok

  defp push_record_deletion(%DnsRecord{} = record) do
    record = Repo.preload(record, :dns_zone)

    case providers_for_scope(record.scope) do
      [] ->
        leave_at_provider(record, "no DNS provider is set up for the #{record.scope} scope")

      providers ->
        delete_at_each(providers, record)
    end
  end

  defp delete_at_each(providers, record) do
    case for {:error, reason} <- Enum.map(providers, &delete_at(&1, record)), do: reason do
      [] -> :ok
      reasons -> {:error, Enum.join(reasons, "; ")}
    end
  end

  defp delete_at(provider, record) do
    case delete_by_id(provider, record) do
      :ok -> :ok
      {:error, :not_configured} -> leave_at_provider(record, unset(provider))
      {:error, reason} -> {:error, ProviderError.sentence(provider, reason)}
    end
  end

  defp unset(provider), do: ProviderError.sentence(provider, :not_configured)

  # The answer to its create never came.
  defp delete_by_id(provider, %DnsRecord{provider_record_id: nil} = record),
    do: delete_by_identity(provider, record, nil)

  defp delete_by_id(provider, %DnsRecord{dns_zone: zone} = record) do
    with {:error, reason} = refused <- provider.delete_record(zone, record.provider_record_id) do
      if unknown_id?(reason), do: delete_by_identity(provider, record, refused), else: refused
    end
  end

  # The provider does not know the id. Its own list says whether the record is gone, which is
  # what was asked for, or there under another id.
  defp delete_by_identity(provider, %DnsRecord{dns_zone: zone} = record, refused) do
    with {:ok, records} <- list_at(provider, zone) do
      match = Enum.find(records, &same_record?(&1, record, zone))

      cond do
        refused != nil and holds_id?(records, record.provider_record_id) -> refused
        match -> provider.delete_record(zone, match.id)
        true -> :ok
      end
    end
  end

  # Nobody is left to refuse the deletion, and HIAB can't do it. Keeping the row would make
  # the app it belongs to impossible to remove.
  defp leave_at_provider(record, why) do
    ActivityLog.warn(
      "dns",
      "Forgot the #{record.type} record #{record_fqdn(record)} without deleting it: #{why}. " <>
        "It may still exist where it was published.",
      if(record.deployment_id, do: %{deployment_id: record.deployment_id}, else: %{})
    )

    :ok
  end

  defp providers_for_scope(:public) do
    case Homelab.Config.public_dns_provider() do
      nil -> []
      provider -> [provider]
    end
  end

  defp providers_for_scope(:internal) do
    case Homelab.Config.internal_dns_provider() do
      nil -> []
      provider -> [provider]
    end
  end

  defp providers_for_scope(:both) do
    providers_for_scope(:public) ++ providers_for_scope(:internal)
  end

  defp get_or_create_zone(zone_name) do
    case get_dns_zone_by_name(zone_name) do
      {:ok, zone} -> {:ok, zone}
      {:error, :not_found} -> create_dns_zone(%{name: zone_name, provider: "manual"})
    end
  end

  defp upsert_dns_record(zone, attrs) do
    existing =
      DnsRecord
      |> where(dns_zone_id: ^zone.id)
      |> where(name: ^attrs.name)
      |> where(type: ^attrs.type)
      |> where(scope: ^attrs.scope)
      |> where([r], is_nil(r.owner))
      |> Repo.one()

    case existing do
      nil ->
        case create_dns_record(attrs) do
          {:ok, record} ->
            push_record_to_provider(record)
            {:ok, record}

          error ->
            error
        end

      record ->
        case update_dns_record(record, attrs) do
          {:ok, record} ->
            push_record_to_provider(record)
            {:ok, record}

          error ->
            error
        end
    end
  end

  defp extract_zone_name(fqdn) do
    parts = String.split(fqdn, ".")

    if length(parts) > 2 do
      parts |> Enum.take(-2) |> Enum.join(".")
    else
      fqdn
    end
  end

  defp extract_record_name(fqdn, zone_name) do
    case String.trim_trailing(fqdn, ".#{zone_name}") do
      ^fqdn -> "@"
      name -> name
    end
  end

  # Interfaces the daemon owns. Their addresses are this host talking to its own
  # containers, so they are never an answer to "which network are my clients on" — and
  # offering one would produce an allowlist admitting every container on the box.
  @container_interfaces ~w(docker docker0 docker_gwbridge)
  @container_prefixes ~w(br- veth virbr)

  @doc """
  The CIDRs this host is actually on, widest interface first, as an allowlist can use
  them directly.

  Read from the interfaces rather than assumed, because the assumption is wrong on
  ordinary hardware: a `/24` is the reflex and this developer's LAN is a `/22`, so a
  guessed range would silently exclude half of it. The netmask the interface reports is
  the only thing that knows.

  Docker's own bridges are excluded (see `@container_interfaces`). Everything else is
  offered, including VPN interfaces — a WireGuard or ZeroTier subnet is exactly the
  other network someone reaching a database over a TCP route is coming from.

  Deliberately NOT built on `Deployments.detect_ip_config/0`. That answers a different
  question — which single address to publish as an A record — by taking the first
  non-loopback address it finds, container bridges included.
  """
  @spec host_networks() :: [String.t()]
  def host_networks do
    host_addresses()
    |> Enum.map(& &1.cidr)
    |> Enum.uniq()
    |> Enum.sort_by(&prefix_length/1)
  end

  @doc """
  Every address this host holds, each labelled with the interface carrying it.

  The interface name is what makes the list choosable. `192.168.0.0/22` and
  `10.244.0.0/16` say nothing about which is the LAN and which is a VPN; `enp73s0` and
  `ztwdjnw6im` say it immediately, and that is the distinction anyone picking one is
  actually making.

  Same exclusions as `host_networks/0` — the daemon's bridges are this host talking to
  its own containers, never a network its clients are on.
  """
  @spec host_addresses() :: [%{interface: String.t(), address: String.t(), cidr: String.t()}]
  def host_addresses do
    host_interfaces()
    |> Enum.flat_map(&interface_addresses/1)
    |> Enum.sort_by(& &1.interface)
  end

  # An address reserved for documentation (RFC 5737). Nothing listens on it and nothing
  # is sent to it — see `routed_source_address/0`.
  @route_probe {192, 0, 2, 1}

  @publish_address_setting "dns_publish_address"

  @doc "The settings key holding the operator's chosen publish address."
  def publish_address_setting, do: @publish_address_setting

  @doc """
  The address deployment DNS records point at.

  The OPERATOR'S CHOICE when they have made one — `host_addresses/0` is offered on the
  DNS settings page, labelled by interface, and the chosen address is stored under
  `#{@publish_address_setting}`. A multi-homed host has no single right answer that this
  code can work out: which of a LAN, a VPN and a management network clients should be
  sent to is a decision about the network, not a fact about it.

  A stored address that no longer exists falls through to detection rather than being
  published. An interface can be renamed or a VPN can be down, and a record pointing at
  an address the host no longer holds resolves to nothing — worse than a detected one
  that at least answers.

  Detection is the default, and asks the KERNEL rather than ranking interfaces: opening
  a UDP socket and connecting it performs a routing lookup and binds the source address
  the host would send from. `connect` on a datagram socket transmits nothing — it fixes
  the peer and selects a route — so this touches the network stack without touching the
  network, and `@route_probe` is a documentation address that is never contacted.

  Detection replaced taking the first non-loopback address `:inet.getifaddrs/0` happened
  to return, which on a host running containers includes the daemon's bridges: the
  answer depended on interface ordering and could be `172.17.0.1`, an address reachable
  from nowhere, published as the A record for every app on the box.

  The interface scan remains the last resort, for a host with no route to look up at all.
  """
  @spec host_ip() :: String.t() | nil
  def host_ip, do: chosen_address() || routed_source_address() || first_host_address()

  defp chosen_address do
    chosen =
      @publish_address_setting |> Homelab.Settings.get_cached("") |> to_string() |> String.trim()

    if chosen != "" and Enum.any?(host_addresses(), &(&1.address == chosen)) do
      chosen
    else
      nil
    end
  end

  defp routed_source_address do
    case :gen_udp.open(0, [:binary, active: false]) do
      {:ok, socket} ->
        try do
          resolve_source_address(socket)
        after
          :gen_udp.close(socket)
        end

      _ ->
        nil
    end
  end

  defp resolve_source_address(socket) do
    with :ok <- :gen_udp.connect(socket, @route_probe, 53),
         {:ok, {address, _port}} <- :inet.sockname(socket),
         true <- routable_v4?(address) do
      address |> :inet.ntoa() |> to_string()
    else
      _ -> nil
    end
  end

  defp first_host_address do
    case host_addresses() do
      [%{address: address} | _rest] -> address
      [] -> nil
    end
  end

  defp host_interfaces do
    case :inet.getifaddrs() do
      {:ok, interfaces} ->
        Enum.reject(interfaces, fn {name, _opts} -> container_interface?(to_string(name)) end)

      _ ->
        []
    end
  end

  defp container_interface?(name) do
    name in @container_interfaces or String.starts_with?(name, @container_prefixes)
  end

  # One interface can carry several addresses, and `:addr`/`:netmask` come back as
  # repeated keys in declaration order — so they are zipped rather than read with
  # `Keyword.get/2`, which would pair every address with the first mask.
  defp interface_addresses({name, opts}) do
    addresses = Keyword.get_values(opts, :addr)
    masks = Keyword.get_values(opts, :netmask)

    addresses
    |> Enum.zip(masks)
    |> Enum.filter(fn {addr, mask} -> routable_v4?(addr) and tuple_size(mask) == 4 end)
    |> Enum.map(fn {addr, mask} ->
      %{
        interface: to_string(name),
        address: addr |> :inet.ntoa() |> to_string(),
        cidr: cidr(addr, mask)
      }
    end)
  end

  defp routable_v4?({127, _, _, _}), do: false
  # What an unbound socket reports, and never an address anything reaches this host on.
  defp routable_v4?({0, 0, 0, 0}), do: false
  defp routable_v4?(addr) when tuple_size(addr) == 4, do: true
  defp routable_v4?(_addr), do: false

  defp cidr({a, b, c, d}, {ma, mb, mc, md} = mask) do
    network =
      {Bitwise.band(a, ma), Bitwise.band(b, mb), Bitwise.band(c, mc), Bitwise.band(d, md)}

    "#{network |> :inet.ntoa() |> to_string()}/#{mask_bits(mask)}"
  end

  defp mask_bits({a, b, c, d}) do
    [a, b, c, d]
    |> Enum.map_join(&Integer.to_string(&1, 2))
    |> String.graphemes()
    |> Enum.count(&(&1 == "1"))
  end

  defp prefix_length(cidr) do
    case String.split(cidr, "/") do
      [_network, bits] -> String.to_integer(bits)
      _ -> 32
    end
  end
end
