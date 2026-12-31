defmodule Homelab.Networking.DnsRecord do
  use Ecto.Schema
  import Ecto.Changeset

  alias Homelab.Networking.Hostname

  @types ~w(A AAAA CNAME MX TXT SRV NS)

  schema "dns_records" do
    field :name, :string
    field :type, :string
    field :value, :string
    field :ttl, :integer, default: 300

    # MX has a priority; SRV has all three; no other type has any.
    field :priority, :integer
    field :weight, :integer
    field :port, :integer

    field :scope, Ecto.Enum,
      values: [:public, :internal, :both],
      default: :public

    field :provider_record_id, :string
    field :managed, :boolean, default: true

    # The feature that keeps this record in step (`Networking.ensure_internal_records/3`),
    # nil for a record of an app's deploy or of the operator.
    field :owner, :string

    # When a provider was asked to create the record of an owner, unless it refused. With no
    # `provider_record_id` beside it the answer never came, and the record may be there.
    field :create_sent_at, :utc_datetime

    # Whether this record actually reached its provider. Every provider failure used to
    # be swallowed into `:ok` and reported as success, and there was no field that could
    # say otherwise — a record that never left the box looked exactly like one serving
    # traffic. nil on both means "never attempted, or written before this existed".
    field :last_synced_at, :utc_datetime
    field :last_sync_error, :string

    belongs_to :dns_zone, Homelab.Networking.DnsZone
    belongs_to :deployment, Homelab.Deployments.Deployment

    timestamps()
  end

  @type t :: %__MODULE__{}

  @required_fields ~w(name type value dns_zone_id)a
  @optional_fields ~w(ttl priority weight port scope provider_record_id managed deployment_id
                      last_synced_at last_sync_error)a
  @sync_fields ~w(provider_record_id create_sent_at last_synced_at last_sync_error)a
  @number_fields ~w(priority weight port)a

  @doc "The record types a row can have."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "The fields of `priority`, `weight` and `port` that a record of `type` has."
  @spec number_fields(String.t() | nil) :: [atom()]
  def number_fields("MX"), do: [:priority]
  def number_fields("SRV"), do: @number_fields
  def number_fields(_type), do: []

  @doc """
  The changeset for a record. It does not cast `owner`: the record form builds this from
  browser params, and only `owned_changeset/3` may set it.
  """
  def changeset(record, attrs) do
    record
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_inclusion(:type, @types)
    |> validate_length(:value, max: 255)
    |> validate_number(:ttl, greater_than: 0)
    |> validate_numbers()
    |> validate_target()
    |> validate_srv_name()
    |> foreign_key_constraint(:dns_zone_id)
    |> foreign_key_constraint(:deployment_id)
  end

  @doc "The changeset for a record that `owner` keeps in step."
  def owned_changeset(record, attrs, owner) do
    record
    |> changeset(attrs)
    |> put_change(:owner, owner)
    |> validate_required([:owner])
    |> validate_length(:owner, max: 120)
    |> unique_constraint(:name,
      name: :dns_records_owned_identity_index,
      message: "is already kept in step by another owner"
    )
  end

  @doc """
  The changeset for what the provider said about a record. It leaves the record's own fields
  alone, so the outcome can be stored on a row whose fields `changeset/2` would refuse, such
  as an MX record saved without a priority.
  """
  def sync_changeset(record, attrs), do: cast(record, attrs, @sync_fields)

  # A field foreign to the type is refused here instead of reaching a provider that rejects
  # it, or one that drops it.
  defp validate_numbers(changeset) do
    type = get_field(changeset, :type)
    needed = number_fields(type)

    changeset = validate_required(changeset, needed)

    Enum.reduce(@number_fields, changeset, fn field, changeset ->
      cond do
        field in needed ->
          validate_number(changeset, field,
            greater_than_or_equal_to: 0,
            less_than_or_equal_to: 65_535
          )

        get_field(changeset, field) == nil ->
          changeset

        true ->
          add_error(changeset, field, "does not apply to #{type} records")
      end
    end)
  end

  # The next two read the field rather than the change, because changing only the type can
  # make a value or a name wrong that was right before.
  #
  # MX and SRV point at a host by name. RFC 2181 and RFC 2782 rule out an address there.
  defp validate_target(changeset) do
    changeset = update_target(changeset)

    if targets_host?(changeset) and not host_name?(get_field(changeset, :value)),
      do: add_error(changeset, :value, "must be a host name, not an address"),
      else: changeset
  end

  defp update_target(changeset) do
    if targets_host?(changeset),
      do: update_change(changeset, :value, &canonical_host/1),
      else: changeset
  end

  defp targets_host?(changeset) do
    get_field(changeset, :type) in ~w(MX SRV) and is_binary(get_field(changeset, :value))
  end

  defp canonical_host(nil), do: nil
  defp canonical_host(host), do: host |> String.downcase() |> String.trim_trailing(".")

  defp host_name?(host) do
    Hostname.normalize(host) == host and Hostname.valid?(host) and
      match?({:error, _}, :inet.parse_address(String.to_charlist(host)))
  end

  @srv_name ~r/^_[a-z0-9-]+\._(tcp|udp|tls|sctp)(\..+)?$/i

  defp validate_srv_name(changeset) do
    name = get_field(changeset, :name)

    if get_field(changeset, :type) == "SRV" and is_binary(name) and not (name =~ @srv_name),
      do:
        add_error(
          changeset,
          :name,
          "must start with a service and a protocol, such as _imaps._tcp"
        ),
      else: changeset
  end
end
