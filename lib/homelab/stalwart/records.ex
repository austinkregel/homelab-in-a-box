defmodule Homelab.Stalwart.Records do
  @moduledoc """
  The internal DNS records of a mail domain: the MX that mail for it goes by, and the SRV
  records mail apps find the server with. They belong to the mail server's app, so removing
  the app removes them first.

  A record of these types at these names that HIAB did not publish is somebody's. It is never
  changed, and nothing is published beside it.
  """

  import Ecto.Query

  alias Homelab.{Config, Networking, Repo}
  alias Homelab.Deployments.Releases
  alias Homelab.Networking.DnsRecord
  alias Homelab.Stalwart.Server

  @type spec :: Networking.internal_record_spec()

  @services [
    {"_submission._tcp", 587},
    {"_submissions._tcp", 465},
    {"_imaps._tcp", 993},
    {"_caldavs._tcp", 443},
    {"_carddavs._tcp", 443}
  ]

  @doc "The records that point a mail domain at `host`, named relative to the domain."
  @spec specs(String.t()) :: [spec()]
  def specs(host) do
    [
      %{type: "MX", name: "@", value: host, priority: 10}
      | for {name, port} <- @services do
          %{type: "SRV", name: name, value: host, priority: 0, weight: 1, port: port}
        end
    ]
  end

  @doc "Whether `domain` has none of these records but the ones of `server`, if there is one."
  @spec check_free(String.t(), String.t(), Server.t() | nil) :: :ok | {:error, term()}
  def check_free(domain, host, server \\ nil) do
    case inspect_records(domain, host, server) do
      {:ok, %{others: []}} -> :ok
      {:ok, %{others: others}} -> {:error, {:mail_records_exist, provider(), others}}
      {:error, _reason} = error -> error
    end
  end

  @doc "Whether no record at `host` would be replaced by the address HIAB publishes there."
  @spec check_address_free(String.t()) :: :ok | {:error, term()}
  def check_address_free(host) do
    case Networking.addresses_of_others(host) do
      {:ok, []} -> :ok
      {:ok, others} -> {:error, {:address_record_exists, provider(), host, others}}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Publishes them for `server`, unless somebody else's are there. The ones for an address it had
  before go, and so does what the app has at that address.
  """
  @spec publish(Server.t()) :: :ok | {:error, term()}
  def publish(%Server{domain: domain, deployment: deployment} = server) do
    owner = Networking.deployment_owner(deployment.id)

    with :ok <- check_free(domain, deployment.domain, server),
         {:ok, _records} <-
           Networking.ensure_internal_records(owner, domain, specs(deployment.domain)),
         do: Networking.delete_former_dns_records(deployment)
  end

  @doc """
  Whether HIAB published every record for the address `server` has now, and none is left of
  another. It does not ask the provider.
  """
  @spec up_to_date?(Server.t()) :: boolean()
  def up_to_date?(%Server{deployment: %{id: id, domain: host} = deployment}) do
    owner = Networking.deployment_owner(id)
    rows = Repo.all(from r in DnsRecord, where: r.owner == ^owner)

    length(rows) == length(specs(host)) and
      Enum.all?(rows, &(&1.value == host and &1.provider_record_id != nil)) and
      Networking.former_dns_records(deployment) == []
  end

  @doc """
  `publish/1` for the operator, who can ask at any time. Refused while a release of the app
  runs: one that is undoing an install has deleted them, or is about to.
  """
  @spec publish_again(Server.t()) :: :ok | {:error, term()}
  def publish_again(%Server{deployment_id: id} = server) do
    if Releases.active_release_driving(id),
      do: {:error, :release_running},
      else: publish(server)
  end

  @doc "Every record of `server`, with whether the provider has it now."
  @spec published(Server.t()) :: {:ok, [{spec(), boolean()}]} | {:error, term()}
  def published(%Server{domain: domain, deployment: %{domain: host}} = server) do
    with {:ok, %{published: published}} <- inspect_records(domain, host, server),
         do: {:ok, for(spec <- specs(host), do: {spec, spec in published})}
  end

  defp inspect_records(domain, host, server) do
    owner = server && Networking.deployment_owner(server.deployment_id)
    Networking.inspect_internal_records(owner, domain, specs(host))
  end

  @doc "What the internal DNS provider is called, or nil without one."
  @spec provider() :: String.t() | nil
  def provider do
    if provider = Config.internal_dns_provider(), do: provider.display_name()
  end

  @doc "Why the records were not published, as a sentence, or nil for a reason of another kind."
  @spec describe(term()) :: String.t() | nil
  def describe(:no_internal_dns_provider) do
    "HIAB has no DNS provider for your own network. Set one up under Settings › DNS & Domains: " <>
      "mail is found by MX and SRV records."
  end

  def describe({:unsupported_record_types, _driver, types}) do
    "#{provider()} cannot hold #{Enum.join(types, " and ")} records through HIAB, and mail is " <>
      "found by them."
  end

  def describe({:no_dns_zone_for, domain}), do: "HIAB has no DNS zone for #{domain}."
  def describe({:dns_list_failed, sentence}), do: "Its DNS records were not read. #{sentence}"

  def describe({:mail_records_exist, provider, records}) do
    "#{provider} already has records for mail at this domain, and HIAB did not make them: " <>
      "#{Enum.map_join(records, ", ", &label/1)}. HIAB leaves them as they are. Delete them " <>
      "there first if nothing uses them."
  end

  def describe({:address_record_exists, provider, host, records}) do
    "#{provider} already has a record at #{host}, and HIAB did not make it for an app: " <>
      "#{Enum.map_join(records, ", ", &label/1)}. HIAB leaves it as it is. Choose another " <>
      "address, or delete the record there first if nothing uses it."
  end

  def describe({:internal_dns_records_failed, failures}) do
    "Not every DNS record was published: " <>
      Enum.map_join(failures, "; ", fn {record, reason} ->
        "#{record.type} #{record.name}: #{if is_binary(reason), do: reason, else: inspect(reason)}"
      end)
  end

  def describe({:internal_records_busy, _owner}),
    do: "HIAB is publishing or deleting its DNS records right now."

  def describe({:owner_removed, _owner}),
    do: "Stalwart was removed, so its DNS records were not published."

  def describe(:release_running),
    do: "A release of Stalwart is running. Publish them when it is done."

  def describe({:dns_deletion_failed, failures}),
    do: "Its DNS records were not deleted. #{Networking.describe_deletion_failure(failures)}"

  def describe(_reason), do: nil

  defp label(%{type: type, name: name, value: value} = record) do
    port = if record[:port], do: ":#{record.port}"
    "#{type} #{name} → #{String.trim_trailing(value, ".")}#{port}"
  end
end
