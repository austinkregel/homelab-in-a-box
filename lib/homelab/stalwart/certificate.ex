defmodule Homelab.Stalwart.Certificate do
  @moduledoc """
  The mail server's certificate. Traefik orders it, because the web admin's route is on the
  same hostname, and renews it. HIAB copies that one certificate and its key into a volume the
  mail server reads and cannot write.

  Traefik's own store is never mounted there: it has the private key of every certificate.
  """

  alias Homelab.Deployments.{Deployment, SpecBuilder}
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Infrastructure.AcmeCertificates
  alias Homelab.{Repo, Stalwart}
  alias Homelab.Services.ActivityLog
  alias Homelab.Stalwart.{Cli, Helpers, Plan, Roles, Server}

  @cert "cert.pem"
  @key "key.pem"

  # When Traefik v3.6 renews a certificate, without its `certificatesDuration` setting, which
  # HIAB does not set: 30 days before it expires, looking once a day. See
  # `getCertificateRenewDurations` and `renewCertificates` in its pkg/provider/acme/provider.go.
  @renewed_before_expiry 30
  @looks_every 1

  @doc """
  Copies the certificate for the address of `deployment` and has the mail server use it, and
  call itself by that name. Waits for Traefik to have it, and fails with what Traefik says when
  it still has none after `timeout` milliseconds.
  """
  @spec install(Server.t(), Deployment.t(), non_neg_integer()) :: :ok | {:error, term()}
  def install(%Server{} = server, %Deployment{} = deployment, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    with {:ok, certificate} <- await(deployment.domain, deadline),
         {:ok, _changed?} <- write(deployment, certificate),
         {:ok, login} <- Server.login(server),
         plan = Plan.certificate(deployment.domain, path(@cert), path(@key)),
         :ok <- Cli.apply(deployment.external_id, login, plan),
         :ok <- reload(deployment) do
      record!(server, %{
        certificate_name: deployment.domain,
        certificate_expires_at: certificate.not_after,
        certificate_error: nil
      })
    end
  end

  @doc """
  Copies the certificate the mail server has again when Traefik has renewed it, and has the
  mail server read it. A failure is kept for the Mail page and goes on the Activity feed, and
  so does a renewal that Traefik is late with.

  Does nothing without a mail server, or before its install has copied one.
  """
  @spec refresh() :: :ok | {:error, term()}
  def refresh do
    case Stalwart.server() do
      %Server{certificate_name: name} = server when is_binary(name) -> refresh(server)
      _ -> :ok
    end
  end

  # A release that moves the mail server gives it another certificate. Until then it keeps
  # this one, whatever its app's address is.
  defp refresh(%Server{deployment: deployment, certificate_name: host} = server) do
    with {:ok, certificate} <- held_by_traefik(host),
         {:ok, changed?} <- write(deployment, certificate),
         # After a failure the files can be new ones it was never told about.
         :ok <- if(changed? or server.certificate_error, do: reload(deployment), else: :ok),
         :ok <- in_time(certificate, host) do
      if changed? do
        ActivityLog.info(
          "tls",
          "Gave the mail server the renewed certificate for #{host}",
          %{deployment_id: deployment.id}
        )
      end

      record!(server, %{
        certificate_expires_at: certificate.not_after,
        certificate_error: nil
      })
    else
      {:error, reason} = error ->
        message = Stalwart.describe(reason)
        record!(server, %{certificate_error: message})

        ActivityLog.error(
          "tls",
          "The mail server's certificate was not renewed: #{message}",
          %{deployment_id: deployment.id}
        )

        error
    end
  end

  # One that was made less than 30 days before it expires is renewed the next time Traefik
  # looks.
  defp in_time(%{not_before: from, not_after: until}, host) do
    due =
      until
      |> DateTime.add(-@renewed_before_expiry, :day)
      |> then(&Enum.max([&1, from], DateTime))

    if DateTime.before?(DateTime.add(due, @looks_every, :day), DateTime.utc_now()),
      do: {:error, {:certificate_overdue, DateTime.to_date(due), traefik_says(host)}},
      else: :ok
  end

  defp record!(server, attrs) do
    server |> Server.certificate_changeset(attrs) |> Repo.update!()
    :ok
  end

  # -- what Traefik has --

  defp await(host, deadline) do
    case held_by_traefik(host) do
      {:ok, certificate} ->
        {:ok, certificate}

      {:error, _not_yet} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:certificate_not_ordered, host, traefik_says(host)}}
        else
          Process.sleep(Application.get_env(:homelab, :mail_certificate_poll_ms, 3_000))
          await(host, deadline)
        end
    end
  end

  defp held_by_traefik(host) do
    with {:ok, certificates} <- AcmeCertificates.list() do
      case AcmeCertificates.only_for(certificates, host) do
        nil -> {:error, {:no_certificate_only_for, host}}
        certificate -> {:ok, certificate}
      end
    end
  end

  # The last error Traefik logged about the host, or whether it runs at all.
  defp traefik_says(host) do
    path = "/containers/homelab-traefik/logs?stdout=true&stderr=true&tail=1000"

    with {:ok, %{"State" => %{"Status" => "running"}}} <-
           Client.get("/containers/homelab-traefik/json"),
         {:ok, log} when is_binary(log) <- Client.get(path) do
      ~r/ERR [^\n]*/
      |> Regex.scan(String.replace(log, ~r/\e\[[0-9;]*m/, ""))
      |> List.flatten()
      |> Enum.filter(&String.contains?(&1, host))
      |> List.last()
      |> then(&(&1 || "Traefik is running and has logged no error about it."))
    else
      {:ok, %{"State" => %{"Status" => status}}} -> "Traefik's container is #{status}."
      {:error, {:not_found, _}} -> "There is no Traefik container."
      {:error, reason} -> "Docker did not say what state Traefik is in: #{inspect(reason)}."
    end
  end

  # -- the mail server's copy --

  defp path(file), do: "#{Roles.certificate_path()}/#{file}"

  # Returns whether the certificate was another one. The key is only ever written: comparing
  # the certificate says whether both are current, and the key goes in first.
  defp write(deployment, certificate) do
    folder = Roles.certificate_path()

    %{source: volume} =
      deployment |> SpecBuilder.volumes() |> Enum.find(&(&1.target == folder))

    mounts = [%{"Type" => "volume", "Source" => volume, "Target" => folder}]

    Helpers.with_none_left(Helpers.certificate(), fn -> write_to(mounts, certificate) end)
  end

  defp write_to(mounts, certificate) do
    with {:ok, helper} <- HelperContainer.create(mounts, Helpers.certificate()) do
      result = write_with(helper, certificate)
      with :ok <- HelperContainer.remove(helper), do: result
    end
  end

  # Each file is replaced in one move, so the mail server never reads half of one.
  defp write_with(helper, %{certificate: certificate, key: key}) do
    files = [{"new/#{@cert}", certificate}, {"new/#{@key}", key}]

    script = """
    set -e
    if cmp -s /new/#{@cert} #{path(@cert)}; then echo same; exit 0; fi
    for file in #{@key} #{@cert}; do
      cp /new/$file #{Roles.certificate_path()}/.$file
      chown #{Roles.owner()} #{Roles.certificate_path()}/.$file
      chmod 400 #{Roles.certificate_path()}/.$file
      mv #{Roles.certificate_path()}/.$file #{Roles.certificate_path()}/$file
    done
    """

    with :ok <- HelperContainer.put_files(helper, files),
         {:ok, output} <- HelperContainer.run(helper, script),
         do: {:ok, String.trim(output) != "same"}
  end

  # Stalwart reads the files again on SIGHUP and keeps its connections. One that is stopped
  # reads them when it starts.
  defp reload(%Deployment{external_id: nil}), do: :ok

  defp reload(%Deployment{external_id: id}) do
    case Client.get("/containers/#{id}/json") do
      {:ok, %{"State" => %{"Running" => true}}} ->
        with {:error, reason} <- signal(id), do: {:error, {:certificate_not_reloaded, reason}}

      {:ok, _stopped} ->
        :ok

      {:error, reason} ->
        {:error, {:certificate_not_reloaded, reason}}
    end
  end

  defp signal(id) do
    with {:ok, _} <- Client.post("/containers/#{id}/kill?signal=HUP"), do: :ok
  end
end
