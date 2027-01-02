defmodule Homelab.Stalwart do
  @moduledoc """
  The mail, calendar and contacts server HIAB installs, for the network it is on and no
  further: the app of `Homelab.Stalwart.Roles`, as a `Homelab.CuratedStack`.
  """

  import Ecto.Query

  alias Homelab.{CuratedStack, Deployments}
  alias Homelab.Deployments.{Deployment, Release, SpecBuilder}
  alias Homelab.Docker.Client
  alias Homelab.Repo
  alias Homelab.Stalwart.{Helpers, Preflight, Records, Roles, Server}
  alias Homelab.Tenants.Tenant

  @typedoc """
  `space` is the id of an existing space, or the attributes of one to create. The rest is
  described at `t:Homelab.Stalwart.Roles.context/0`.
  """
  @type install_opts :: %{
          space: integer() | map(),
          host: String.t(),
          domain: String.t(),
          inbox: String.t()
        }

  @doc "The mail server, with its app and the app's space, or nil."
  @spec server() :: Server.t() | nil
  def server, do: Repo.one(from s in Server, preload: [deployment: [:tenant, :app_template]])

  @doc "The mail server that is the deployment `deployment_id`."
  @spec server!(integer()) :: Server.t()
  def server!(deployment_id), do: Repo.get_by!(Server, deployment_id: deployment_id)

  @doc """
  The steps a release of the deployment `deployment_id` has besides those of every release:
  the ones for once its image is pulled, and the ones for once its app is reachable through the
  proxy. None unless it is the mail server. Each skips itself when what it does is done.
  """
  @spec release_steps(integer()) :: {[map()], [map()]}
  def release_steps(deployment_id) do
    if Repo.exists?(from s in Server, where: s.deployment_id == ^deployment_id) do
      {[%{stage: :prepare, type: :set_up_mail_server, resource_handle: %{}}],
       [
         %{stage: :reachability, type: :copy_mail_certificate, resource_handle: %{}},
         %{stage: :reachability, type: :publish_mail_records, resource_handle: %{}}
       ]}
    else
      {[], []}
    end
  end

  @doc """
  Whether `deployment` may get a container. A mail server may not before its volumes are set
  up: without its settings it would let mail out.
  """
  @spec ready_to_run(Deployment.t()) :: :ok | {:error, {:mail_server_not_set_up, integer()}}
  def ready_to_run(%Deployment{id: id}) do
    if Repo.exists?(from s in Server, where: s.deployment_id == ^id and is_nil(s.set_up_at)),
      do: {:error, {:mail_server_not_set_up, id}},
      else: :ok
  end

  @doc """
  Whether `attrs` can be saved on `deployment`. The mail server gets an address only where one
  could be installed, see `Homelab.Stalwart.Preflight.check_move/2`. The refusal is an error on
  `:domain`.
  """
  @spec check_update(Deployment.t(), map()) :: :ok | {:error, Ecto.Changeset.t()}
  def check_update(%Deployment{} = deployment, attrs)
      when is_map_key(attrs, :domain) or is_map_key(attrs, "domain") do
    changeset = Deployment.changeset(deployment, attrs)

    with true <- changeset.valid?,
         {:ok, host} <- Ecto.Changeset.fetch_change(changeset, :domain),
         %Server{} = server <- Repo.get_by(Server, deployment_id: deployment.id),
         {:error, reason} <- Preflight.check_move(server, host) do
      {:error, Ecto.Changeset.add_error(changeset, :domain, describe(reason))}
    else
      _allowed -> :ok
    end
  end

  def check_update(%Deployment{}, _attrs), do: :ok

  @doc """
  Prepares the volumes of the deployments `ids` to be deleted, when one is the mail server:
  removes what a set-up that was stopped left mounted on them, and forgets that they were set
  up.
  """
  @spec release_volumes([integer()]) :: :ok | {:error, term()}
  def release_volumes(ids) do
    case Repo.one(from s in Server, where: s.deployment_id in ^ids) do
      nil -> :ok
      server -> with :ok <- Helpers.remove_all(), do: Server.forget_set_up!(server)
    end
  end

  @doc """
  Has the next release set the mail server up again when the volume `name`, which is deleted,
  was the one of its database. Its mail and its settings are in that one only.
  """
  @spec volume_deleted(String.t()) :: :ok
  def volume_deleted(name) do
    with %Server{deployment: deployment} = server <- server(),
         mounts = SpecBuilder.volumes(deployment),
         true <- Enum.any?(mounts, &(&1.target == Roles.data_path() and &1.source == name)) do
      Server.forget_set_up!(server)
    else
      _another -> :ok
    end
  end

  @doc """
  The state of its container: Docker's health check when it is running, and the state Docker
  names otherwise.
  """
  @spec state(Server.t()) :: {:ok, String.t()} | {:error, term()}
  def state(%Server{deployment: %{external_id: nil}}), do: {:ok, "not created"}

  def state(%Server{deployment: %{external_id: id}}) do
    case Client.get("/containers/#{id}/json") do
      {:ok, %{"State" => %{"Status" => "running", "Health" => %{"Status" => health}}}} ->
        {:ok, health}

      {:ok, %{"State" => %{"Status" => status}}} ->
        {:ok, status}

      {:error, {:not_found, _}} ->
        {:ok, "gone"}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Installs it. Refused as `Homelab.CuratedStack.install/2` and `Homelab.Stalwart.Preflight`
  say, before anything is created.
  """
  @spec install(install_opts()) ::
          {:ok, %{space: Tenant.t(), release: Release.t()}} | {:error, term()}
  def install(opts) do
    with :ok <- Preflight.check(opts), do: CuratedStack.install(Roles, opts)
  end

  @doc """
  Removes it, with its DNS records and what a set-up that was stopped left behind. Its volumes
  stay.
  """
  @spec remove(Deployment.t()) :: {:ok, Deployment.t()} | {:error, term()}
  def remove(%Deployment{} = deployment),
    do: with(:ok <- Helpers.remove_all(), do: Deployments.destroy_deployment(deployment))

  @doc "What went wrong with the mail server, as a sentence."
  @spec describe(term()) :: String.t()
  def describe({:no_certificate_only_for, host}),
    do: "Traefik has no certificate whose only name is #{host}."

  def describe({:certificate_not_ordered, host, state}),
    do: "Traefik did not get a certificate for #{host}. It says: #{state}"

  def describe({:certificate_overdue, due, state}),
    do: "Traefik was to renew it from #{due}, and still has the same one. It says: #{state}"

  def describe(:acme_store_unparseable),
    do: "The file Traefik keeps its certificates in could not be read."

  def describe({:certificate_not_reloaded, reason}),
    do: "The certificate was copied, but Stalwart could not be told: #{inspect(reason)}."

  def describe({:networks_not_read, reason}),
    do: "Docker did not say what networks its container is on: #{inspect(reason)}."

  def describe({:web_admin_not_downloaded, url, reason}),
    do: "Stalwart's web admin could not be downloaded from #{url}: #{reason}."

  def describe({:web_admin_changed, url, _sha256}),
    do: "The web admin at #{url} is not the one this version of HIAB knows, so it was not used."

  def describe({:stalwart_cli_failed, output}),
    do: "Stalwart refused its settings: #{String.trim(output)}"

  def describe({:stalwart_not_healthy, state}),
    do: "Stalwart did not start: its container is #{inspect(state)}."

  def describe({:mail_helpers_not_removed, reason}) do
    "Docker did not remove a container that an earlier try left behind: #{inspect(reason)}."
  end

  def describe(:mail_server_set_up),
    do: "Its volumes are set up already, and may have mail in them. Nothing was changed."

  def describe(:no_api_key_printed), do: "Stalwart made no API key for HIAB."

  def describe({:undeploy_failed, _reason}),
    do: "Docker did not remove the container. Try again when Docker answers."

  def describe(:held_for_backup),
    do: "A backup or restore of it is running. Try again when that is done."

  def describe({:mail_password_unreadable, account}),
    do: "The password of #{account} cannot be read with the key HIAB has now."

  def describe(reason) do
    Preflight.describe(reason) || Records.describe(reason) ||
      "It stopped with #{inspect(reason)}."
  end
end
