defmodule Homelab.Pluteus.Install do
  @moduledoc """
  What is asked before Pluteus is installed: its space, its address, its client at the
  identity provider, and the folders it reads.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Homelab.Deployments.StackRows
  alias Homelab.Networking.{AppAddress, Hostname}
  alias Homelab.{Pluteus, Storage}
  alias Homelab.Pluteus.Folder

  @new_space "new"

  @primary_key false
  embedded_schema do
    field :space, :string, default: @new_space
    field :domain, :string
    field :oidc_issuer, :string, default: "https://aut.hair"
    field :oidc_client_id, :string
    field :oidc_client_secret, :string, redact: true
    embeds_many :folders, Folder, on_replace: :delete
  end

  @doc "The install with what HIAB suggests: a new space, and a free address."
  def new, do: %__MODULE__{domain: AppAddress.suggest("pluteus")}

  def changeset(install, attrs) do
    fields = [:space, :domain, :oidc_issuer, :oidc_client_id, :oidc_client_secret]

    install
    |> cast(attrs, fields)
    |> update_change(:domain, &Hostname.normalize/1)
    |> validate_required(fields)
    |> validate_change(:space, &validate_space/2)
    |> validate_change(:oidc_issuer, &validate_issuer/2)
    |> AppAddress.validate(:domain)
    |> cast_embed(:folders, sort_param: :folders_sort, drop_param: :folders_drop)
    |> validate_folder_names()
  end

  defp validate_space(:space, @new_space), do: []

  defp validate_space(:space, id) do
    if Enum.any?(Pluteus.installable_spaces(), &(to_string(&1.id) == id)),
      do: [],
      else: [space: "is not a space Pluteus can go into"]
  end

  defp validate_issuer(:oidc_issuer, issuer) do
    case URI.new(issuer) do
      {:ok, %URI{scheme: "https", host: host}}
      when is_binary(host) and host != "" ->
        []

      _ ->
        [oidc_issuer: "is not an https:// address"]
    end
  end

  # Each folder is mounted at a path made of its name.
  defp validate_folder_names(%{changes: %{folders: folders}} = changeset) do
    {folders, _seen} =
      Enum.map_reduce(folders, MapSet.new(), fn folder, seen ->
        name = get_field(folder, :name)

        cond do
          folder.action in [:delete, :replace] or is_nil(name) -> {folder, seen}
          name in seen -> {add_error(folder, :name, "is used by another folder"), seen}
          true -> {folder, MapSet.put(seen, name)}
        end
      end)

    valid? = changeset.valid? and Enum.all?(folders, & &1.valid?)
    %{changeset | changes: %{changeset.changes | folders: folders}, valid?: valid?}
  end

  defp validate_folder_names(changeset), do: changeset

  @doc """
  The addresses the client at the identity provider has to allow for `domain`, as
  `{label, url}`. None while the domain is not a hostname.
  """
  @spec redirect_addresses(String.t() | nil) :: [{String.t(), String.t()}]
  def redirect_addresses(domain) do
    if Hostname.valid?(domain) do
      base = "https://#{Hostname.normalize(domain)}/auth"
      [{"Redirect address", base <> "/callback"}, {"Post-logout address", base <> "/signed-out"}]
    else
      []
    end
  end

  @doc "The spaces to choose from, as `{label, value}`."
  def space_options do
    [
      {"New space: #{new_space().name}", @new_space}
      | Enum.map(Pluteus.installable_spaces(), &{&1.name, to_string(&1.id)})
    ]
  end

  defp new_space, do: StackRows.new_space("pluteus")

  @doc """
  Installs Pluteus as `attrs` say. Returns what `Homelab.Pluteus.install/1` does, or
  `{:error, changeset}` when an answer is refused.
  """
  def run(attrs, _user) do
    with {:ok, install} <- new() |> changeset(attrs) |> apply_action(:insert) do
      install
      |> Map.take([:domain, :oidc_issuer, :oidc_client_id, :oidc_client_secret])
      |> Map.merge(%{
        space: space(install.space),
        folders: Enum.map(install.folders, &Map.take(&1, [:name, :host_path, :days]))
      })
      |> Pluteus.install()
    end
  end

  defp space(@new_space), do: new_space()
  defp space(id), do: String.to_integer(id)

  @doc "What to say once the release is under way."
  def installed(%{space: space}) do
    "Installing Pluteus in #{space.name}. When it is done, its log has a line that starts " <>
      "\"No Administrator exists\", with the secret that makes you its administrator."
  end

  @doc "Why Pluteus was not installed, as a sentence."
  def describe(:pluteus_in_space), do: "That space already has Pluteus."
  def describe(:space_not_found), do: "That space no longer exists."

  def describe({:volumes_exist, names}) do
    "An earlier Pluteus left volumes in that space, and its databases have a password HIAB no " <>
      "longer has. Choose another space, or delete them in Storage if you do not need what " <>
      "is in them: #{Enum.join(names, ", ")}."
  end

  def describe({:connection_error, _} = reason), do: Storage.volume_names_error(reason)
  def describe(reason), do: "It stopped with #{inspect(reason)}."
end
