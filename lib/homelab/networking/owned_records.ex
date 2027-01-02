defmodule Homelab.Networking.OwnedRecords do
  @moduledoc """
  Internal records that one feature keeps in step: a mail domain's MX and SRV records, say.
  The public functions are `Homelab.Networking.ensure_internal_records/3` and
  `remove_internal_records/1`.

  ## No transaction

  Each row is committed as soon as the provider has answered for it, so a call that fails
  halfway leaves a row for every record that is live. A transaction would roll those rows
  back and leave the records with nothing pointing at them. Calling this inside one raises.

  ## One call per owner at a time

  Two calls for one owner would each find a record missing and both create it, so a call holds
  a Postgres advisory lock named after the owner. The lock belongs to a database session, so
  the call keeps one connection checked out of the pool (`POOL_SIZE`, 10 unless set) while it
  waits for the provider. A second call for the same owner is refused at once with
  `{:internal_records_busy, owner}` instead of waiting, which would hold another connection.
  """

  import Ecto.Query

  alias Homelab.Deployments.Deployment
  alias Homelab.Networking
  alias Homelab.Networking.{DnsRecord, DnsZone, ProviderError}
  alias Homelab.Repo

  def ensure(owner, domain, specs) do
    domain = canonical(domain)

    with {:ok, provider} <- internal_provider(),
         :ok <- writes_types(provider, specs),
         {:ok, zone} <- zone_for(domain),
         {:ok, wanted} <- validate(specs, owner, domain, zone) do
      locked(owner, fn -> reconcile_for(owner, wanted) end)
    end
  end

  defp reconcile_for(owner, wanted) do
    with :ok <- still_there(owner), do: reconcile(owner, wanted)
  end

  # Records of an app that was removed would have nothing left to delete them.
  defp still_there("deployment:" <> id = owner) do
    if Repo.exists?(from d in Deployment, where: d.id == ^id),
      do: :ok,
      else: {:error, {:owner_removed, owner}}
  end

  defp still_there(_owner), do: :ok

  def remove(owner) do
    locked(owner, fn -> owner |> rows() |> Networking.delete_dns_records() end)
  end

  @doc """
  Runs `fun` with the rows of `owner`, while nothing else changes them. Takes no lock when
  there are none.
  """
  @spec with_rows(String.t(), ([DnsRecord.t()] -> result)) ::
          result | {:error, {:internal_records_busy, String.t()}}
        when result: term()
  def with_rows(owner, fun) do
    case rows(owner) do
      [] -> fun.([])
      _some -> locked(owner, fn -> owner |> rows() |> fun.() end)
    end
  end

  def inspect(owner, domain, specs) do
    domain = canonical(domain)

    with {:ok, provider} <- internal_provider(),
         :ok <- writes_types(provider, specs),
         {:ok, zone} <- zone_for(domain),
         {:ok, held} <- list(provider, zone) do
      wanted = Map.new(specs, &{&1, row(&1, domain, zone)})
      own = if owner, do: rows(owner), else: []
      others = Enum.reject(held, fn record -> Enum.any?(own, &published_as?(&1, record)) end)

      published =
        for spec <- specs,
            Enum.any?(held, &Networking.same_record?(&1, wanted[spec], zone)),
            do: spec

      {:ok, %{published: published, others: in_the_way(others, Map.values(wanted), zone)}}
    end
  end

  # Whether a record at the provider is the one HIAB wrote for the row. A row whose create was
  # sent and never answered has no id, and is known by all of its fields.
  defp published_as?(%DnsRecord{provider_record_id: nil} = row, held),
    do: row.create_sent_at != nil and Networking.same_record?(held, row, row.dns_zone)

  defp published_as?(row, held), do: row.provider_record_id == to_string(held.id)

  @doc """
  The A, AAAA and CNAME records the internal provider holds at `host`, besides the ones HIAB
  published for an app. An address HIAB publishes there would replace them.
  """
  @spec addresses_of_others(String.t()) :: {:ok, [map()]} | {:error, term()}
  def addresses_of_others(host) do
    host = canonical(host)

    with {:ok, provider} <- internal_provider(),
         {:ok, zone} <- zone_for(host),
         {:ok, held} <- list(provider, zone) do
      at_host =
        for %{type: type, name: name} = record when is_binary(name) <- held,
            type in ~w(A AAAA CNAME) and canonical(name) == host,
            do: record

      ids = Enum.map(at_host, &to_string(&1.id))

      of_apps =
        Repo.all(
          from r in DnsRecord,
            where: r.provider_record_id in ^ids and not is_nil(r.deployment_id),
            select: r.provider_record_id
        )

      {:ok, Enum.reject(at_host, &(to_string(&1.id) in of_apps))}
    end
  end

  defp in_the_way(held, rows, zone) do
    for record <- held,
        Enum.any?(rows, &Networking.same_name_and_type?(record, &1, zone)),
        do: record
  end

  defp list(provider, zone) do
    with {:error, reason} <- provider.list_records(zone),
         do: {:error, {:dns_list_failed, ProviderError.sentence(provider, reason)}}
  end

  defp row(spec, domain, zone) do
    spec
    |> changeset("nobody", domain, zone)
    |> Ecto.Changeset.apply_changes()
  end

  defp internal_provider do
    case Homelab.Config.internal_dns_provider() do
      nil -> {:error, :no_internal_dns_provider}
      provider -> {:ok, provider}
    end
  end

  defp writes_types(provider, specs) do
    case Enum.uniq(Enum.map(specs, & &1.type)) -- provider.supported_types() do
      [] -> :ok
      types -> {:error, {:unsupported_record_types, provider.driver_id(), types}}
    end
  end

  # The longest zone the domain is in. A zone is never made up here: `co.uk` would pass for
  # the zone of `example.co.uk`.
  defp zone_for(domain) do
    labels = String.split(domain, ".")
    names = for n <- 0..(length(labels) - 1), do: labels |> Enum.drop(n) |> Enum.join(".")

    case Repo.all(from z in DnsZone, where: z.name in ^names) do
      [] -> {:error, {:no_dns_zone_for, domain}}
      zones -> {:ok, Enum.max_by(zones, &String.length(&1.name))}
    end
  end

  # Every spec is checked before anything is written.
  defp validate(specs, owner, domain, zone) do
    checked = for spec <- specs, do: {spec, changeset(spec, owner, domain, zone)}

    case for {spec, %{valid?: false} = changeset} <- checked, do: {spec, changeset} do
      [] ->
        {:ok,
         checked
         |> Enum.map(fn {spec, changeset} ->
           {identity(Ecto.Changeset.apply_changes(changeset), zone), spec, changeset}
         end)
         |> Enum.uniq_by(fn {identity, _spec, _changeset} -> identity end)}

      invalid ->
        {:error, {:internal_dns_records_failed, invalid}}
    end
  end

  defp changeset(spec, owner, domain, zone) do
    attrs =
      spec
      |> Map.take([:type, :value, :priority, :weight, :port, :ttl])
      |> Map.merge(%{
        name: name_in_zone(spec.name, domain, zone.name),
        scope: :internal,
        managed: true,
        dns_zone_id: zone.id
      })

    DnsRecord.owned_changeset(%DnsRecord{}, attrs, owner)
  end

  defp name_in_zone(name, domain, zone_name) do
    fqdn = if name == "@", do: domain, else: "#{canonical(name)}.#{domain}"
    if fqdn == zone_name, do: "@", else: String.replace_suffix(fqdn, ".#{zone_name}", "")
  end

  defp reconcile(owner, wanted) do
    existing = Map.new(rows(owner), &{identity(&1, &1.dns_zone), &1})
    wanted_identities = MapSet.new(wanted, &elem(&1, 0))

    # Deletions go first: a provider that allows one record per name and target would refuse
    # the MX that replaces one with another priority.
    deleted =
      for {identity, record} <- existing, identity not in wanted_identities, do: delete(record)

    published =
      for {identity, spec, changeset} <- wanted,
          do: publish(existing[identity], spec, changeset)

    case for {:error, failure} <- deleted ++ published, do: failure do
      [] -> {:ok, rows(owner)}
      failures -> {:error, {:internal_dns_records_failed, failures}}
    end
  end

  defp delete(record) do
    case Networking.delete_dns_records([record]) do
      :ok -> :ok
      {:error, {:dns_deletion_failed, [{_name, reason}]}} -> {:error, {record, reason}}
    end
  end

  # A record that is there already is published again, so one that was changed or deleted at
  # the provider is put right.
  defp publish(existing, spec, changeset) do
    written =
      case existing do
        nil ->
          Repo.insert(changeset)

        record ->
          Networking.update_dns_record(record, %{ttl: Ecto.Changeset.get_field(changeset, :ttl)})
      end

    with {:ok, record} <- written,
         :ok <- Networking.push_record_to_provider(record) do
      :ok
    else
      {:error, reason} -> {:error, {spec, reason}}
    end
  end

  defp rows(owner) do
    Repo.all(
      from r in DnsRecord,
        where: r.owner == ^owner and r.scope == :internal,
        order_by: r.id,
        preload: :dns_zone
    )
  end

  # By full name, so a record keeps its row when a more specific zone is added later.
  defp identity(record, zone), do: Networking.dns_record_identity(%{record | dns_zone: zone})

  defp canonical(name), do: name |> String.downcase() |> String.trim_trailing(".")

  defp locked(owner, fun) do
    if Repo.in_transaction?() do
      raise ArgumentError,
            "internal records cannot be written inside a transaction: rolling it back would " <>
              "forget records that are live at the provider"
    end

    # A checked-out connection has 15 seconds unless told otherwise, and is closed after that,
    # which would drop the lock in the middle of the work. The provider's own timeouts end
    # this.
    Repo.checkout(
      fn ->
        case Repo.query!("SELECT pg_try_advisory_lock(hashtextextended($1, 0))", [key(owner)]) do
          %{rows: [[true]]} ->
            try do
              fun.()
            after
              Repo.query!("SELECT pg_advisory_unlock(hashtextextended($1, 0))", [key(owner)])
            end

          %{rows: [[false]]} ->
            {:error, {:internal_records_busy, owner}}
        end
      end,
      timeout: :infinity
    )
  end

  defp key(owner), do: "dns_owner:" <> owner
end
