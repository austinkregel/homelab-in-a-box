defmodule Homelab.Pluteus.Install do
  @moduledoc """
  What is asked before Pluteus is installed: its space, its address, its client at the
  identity provider, and the folders it reads.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Homelab.CuratedStack.Answers
  alias Homelab.Networking.AppAddress
  alias Homelab.Pluteus
  alias Homelab.Pluteus.{Folder, Roles}

  @slug "pluteus"

  @primary_key false
  embedded_schema do
    field :space, :string, default: Answers.new_space()
    field :domain, :string
    field :oidc_issuer, :string, default: "https://aut.hair"
    field :oidc_client_id, :string
    field :oidc_client_secret, :string, redact: true
    embeds_many :folders, Folder, on_replace: :delete
  end

  @doc "The install with what HIAB suggests: a new space, and a free address."
  def new, do: %__MODULE__{domain: AppAddress.suggest(@slug)}

  def changeset(install, attrs) do
    install
    |> Answers.changeset(attrs, Roles)
    |> cast_embed(:folders, sort_param: :folders_sort, drop_param: :folders_drop)
    |> validate_folder_names()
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

  @doc "The addresses the client at the identity provider has to allow for `domain`."
  @spec redirect_addresses(String.t() | nil) :: [{String.t(), String.t()}]
  def redirect_addresses(domain) do
    Answers.addresses(domain, [
      {"Redirect address", "/auth/callback"},
      {"Post-logout address", "/auth/signed-out"}
    ])
  end

  @doc "The spaces to choose from, as `{label, value}`."
  def space_options, do: Answers.space_options(Roles, @slug)

  @doc """
  Installs Pluteus as `attrs` say. Returns what `Homelab.Pluteus.install/1` does, or
  `{:error, changeset}` when an answer is refused.
  """
  def run(attrs, _user) do
    with {:ok, install} <- new() |> changeset(attrs) |> apply_action(:insert) do
      install
      |> Answers.opts(@slug)
      |> Map.put(:folders, Enum.map(install.folders, &Map.take(&1, [:name, :host_path, :days])))
      |> Pluteus.install()
    end
  end

  @doc "What to say once the release is under way."
  def installed(%{space: space}) do
    "Installing Pluteus in #{space.name}. When it is done, its log has a line that starts " <>
      "\"No Administrator exists\", with the secret that makes you its administrator."
  end

  @doc "Why Pluteus was not installed, as a sentence."
  def describe({:volumes_exist, names}) do
    "An earlier Pluteus left volumes in that space, and its databases have a password HIAB no " <>
      "longer has. Choose another space, or delete them in Storage if you do not need what " <>
      "is in them: #{Enum.join(names, ", ")}."
  end

  def describe(reason), do: Answers.describe(reason, Roles)
end
