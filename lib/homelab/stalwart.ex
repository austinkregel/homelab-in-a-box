defmodule Homelab.Stalwart do
  @moduledoc """
  The mail, calendar and contacts server HIAB installs, for the network it is on and no
  further: the app of `Homelab.Stalwart.Roles`, as a `Homelab.CuratedStack`.
  """

  import Ecto.Query

  alias Homelab.CuratedStack
  alias Homelab.Deployments.Release
  alias Homelab.Docker.Client
  alias Homelab.Repo
  alias Homelab.Stalwart.{Preflight, Records, Roles, Server}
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

  @doc "What went wrong with the mail server, as a sentence."
  @spec describe(term()) :: String.t()
  def describe({:no_certificate_only_for, host}),
    do: "Traefik has no certificate whose only name is #{host}."

  def describe({:certificate_not_ordered, host, state}),
    do: "Traefik did not get a certificate for #{host}. It says: #{state}"

  def describe(:acme_store_unparseable),
    do: "The file Traefik keeps its certificates in could not be read."

  def describe({:certificate_not_reloaded, reason}),
    do: "The certificate was copied, but Stalwart could not be told: #{inspect(reason)}."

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
