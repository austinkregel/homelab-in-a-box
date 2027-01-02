defmodule Homelab.Stalwart.Preflight do
  @moduledoc """
  What has to hold before Stalwart is installed, or gets another address. Everything is looked up
  before anything is changed, so an install that cannot work leaves nothing behind.
  """

  alias Homelab.{Config, Infrastructure, Stalwart}
  alias Homelab.Infrastructure.AcmeCertificates
  alias Homelab.Stalwart.{Records, Server}

  @doc "Whether Stalwart can be installed at `host` for the mail of `domain`."
  @spec check(%{host: String.t(), domain: String.t()}) :: :ok | {:error, term()}
  def check(%{host: host, domain: domain}) do
    with :ok <- one_host(),
         :ok <- none_installed(),
         :ok <- certificates_ordered(),
         :ok <- own_certificate(host),
         :ok <- Records.check_address_free(host),
         do: Records.check_free(domain, host)
  end

  @doc "Whether `server` can be moved to the address `host`."
  @spec check_move(Server.t(), String.t() | nil) :: :ok | {:error, term()}
  def check_move(%Server{}, nil), do: {:error, :mail_server_needs_address}

  def check_move(%Server{domain: domain} = server, host) do
    with :ok <- certificates_ordered(),
         :ok <- own_certificate(host),
         :ok <- Records.check_address_free(host),
         do: Records.check_free(domain, host, server)
  end

  # A Swarm service gets its connections through the routing mesh, which hides who sent them,
  # and can move away from the volume its certificate is copied into.
  defp one_host do
    if Config.orchestrator() == Homelab.Orchestrators.DockerSwarm,
      do: {:error, :docker_swarm},
      else: :ok
  end

  defp none_installed,
    do: if(Stalwart.server(), do: {:error, :mail_server_exists}, else: :ok)

  defp certificates_ordered do
    cond do
      Infrastructure.acme_email() == nil -> {:error, :no_acme_email}
      Infrastructure.dns_token_source() == nil -> {:error, :no_acme_dns_token}
      not Infrastructure.acme_ready?() -> {:error, {:acme_held_back, Config.base_domain()}}
      true -> :ok
    end
  end

  # Traefik orders no certificate for a name that one it has, or is about to order, covers.
  defp own_certificate(host) do
    with nil <- wildcard_over(host),
         {:ok, certificates} <- AcmeCertificates.list(),
         nil <- AcmeCertificates.shared_name(certificates, host) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      name -> {:error, {:shared_certificate, host, name}}
    end
  end

  defp wildcard_over(host) do
    if parent = Config.wildcard_domain_of(host), do: "*.#{parent}"
  end

  @doc "Why it cannot be installed, as a sentence, or nil for a reason of another kind."
  @spec describe(term()) :: String.t() | nil
  def describe(:docker_swarm) do
    "Stalwart cannot be installed on Docker Swarm. Swarm passes connections on without the " <>
      "address they came from, and can move the server away from its certificate."
  end

  def describe(:mail_server_exists), do: "Stalwart is already installed. See Settings › Mail."

  def describe(:mail_server_needs_address),
    do: "Stalwart needs an address: mail apps connect to it by name."

  def describe(:no_acme_email) do
    "Traefik orders no certificates yet, and mail apps need one. Save an email for them under " <>
      "Settings › DNS & Domains."
  end

  def describe(:no_acme_dns_token) do
    "Traefik has no DNS token to prove a certificate's name with, and mail apps need a " <>
      "certificate. Save one under Settings › DNS & Domains."
  end

  def describe({:acme_held_back, base}) do
    "Traefik orders no certificates while #{base} does not resolve, and mail apps need one."
  end

  def describe({:shared_certificate, host, "*." <> _ = wildcard}) do
    "Traefik serves #{host} with the wildcard certificate for #{wildcard}, and HIAB only gives " <>
      "Stalwart a certificate for its own name. Choose an address #{wildcard} does not cover."
  end

  def describe({:shared_certificate, host, _name}) do
    "Traefik serves #{host} with a certificate that has other names in it, and HIAB only gives " <>
      "Stalwart a certificate for its own name. Choose another address."
  end

  def describe(_reason), do: nil
end
