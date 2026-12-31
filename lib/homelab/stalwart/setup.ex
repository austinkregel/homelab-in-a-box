defmodule Homelab.Stalwart.Setup do
  @moduledoc """
  Gives Stalwart its settings before its app starts for the first time.

  Stalwart takes them over its API, which nobody can sign in to yet. So it is started once in
  its recovery mode, with a login made for that start, and once more without, to migrate what
  it was given and to make the key HIAB signs in with from then on. Both are containers with no
  network that are removed at the end. The app never has that login.

  It starts by clearing the volumes. When it is done, that is stored, and it never runs again:
  the volumes have mail in them from then on. Until it is done the app gets no container, see
  `Homelab.Stalwart.ready_to_run/1`.
  """

  alias Homelab.Deployments.{Deployment, SpecBuilder}
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Repo
  alias Homelab.Stalwart.{Cli, Helpers, Password, Plan, Roles, Server, WebAdmin}

  @web_admin "web-admin.zip"
  @recovery_user "recovery"

  @doc """
  Sets up the volumes of `deployment`, which has its associations loaded. What an interrupted
  try left in them is cleared first. Refused once they are set up.
  """
  @spec run(Deployment.t(), Server.t()) :: :ok | {:error, term()}
  def run(%Deployment{} = deployment, %Server{} = server),
    do: Helpers.with_none_left(Helpers.setup(), fn -> set_up(deployment, server) end)

  defp set_up(deployment, server) do
    with {:ok, passwords} <- passwords(server),
         {:ok, web_admin} <- WebAdmin.fetch(),
         :ok <- not_set_up(server),
         :ok <- seed(deployment, web_admin) do
      web_admin = "#{Roles.config_path()}/#{@web_admin}"
      plan = Plan.build(server, deployment.domain, passwords, web_admin)
      recovery = {@recovery_user, Password.generate()}
      admin = {Server.address(server, Server.admin()), passwords[Server.admin()]}

      with :ok <-
             in_a_start(
               deployment,
               server,
               recovery_mode(recovery),
               &Cli.apply(&1, recovery, plan)
             ),
           {:ok, key} <- in_a_start(deployment, server, [], &finish(&1, admin)),
           do: Server.set_up!(server, key)
    end
  end

  # Read again: `server` can be from before another release set it up.
  defp not_set_up(server) do
    if Repo.reload!(server).set_up_at, do: {:error, :mail_server_set_up}, else: :ok
  end

  defp finish(container, admin) do
    with :ok <- Cli.apply(container, admin, Plan.after_migration()),
         do: Cli.create_api_key(container, admin)
  end

  defp recovery_mode({user, password}),
    do: ["STALWART_RECOVERY_MODE=1", "STALWART_RECOVERY_ADMIN=#{user}:#{password}"]

  defp passwords(server) do
    Enum.reduce_while([server.inbox, Server.admin()], {:ok, %{}}, fn account, {:ok, passwords} ->
      case Password.fetch(server.deployment_id, account) do
        {:ok, password} -> {:cont, {:ok, Map.put(passwords, account, password)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp container_name(server), do: "homelab-mail-setup-#{server.deployment_id}"

  defp seed(deployment, web_admin) do
    with {:ok, helper} <- HelperContainer.create(mounts(deployment), Helpers.setup()) do
      result = seed_with(helper, web_admin)
      with :ok <- HelperContainer.remove(helper), do: result
    end
  end

  defp seed_with(helper, web_admin) do
    folders = Enum.join([Roles.config_path(), Roles.data_path(), Roles.certificate_path()], " ")
    config = Jason.encode!(%{"@type" => "RocksDb", "path" => "#{Roles.data_path()}/data"})

    script = """
    set -e
    find #{folders} -mindepth 1 -delete
    cp /seed/* #{Roles.config_path()}/
    chown -R #{Roles.owner()} #{folders}
    """

    with :ok <-
           HelperContainer.put_files(helper, [
             {"seed/config.json", config},
             {"seed/#{@web_admin}", web_admin}
           ]),
         {:ok, _output} <- HelperContainer.run(helper, script),
         do: :ok
  end

  # The certificate's folder is read-only in the app, and written here.
  defp mounts(deployment) do
    for %{source: source, target: target} <- SpecBuilder.volumes(deployment),
        do: %{"Type" => "volume", "Source" => source, "Target" => target}
  end

  # Returns what `fun`, which is given the container, does. A failure of anything after it is
  # one of the whole start.
  defp in_a_start(deployment, server, env, fun) do
    with {:ok, container} <- start(deployment, server, env) do
      result = with :ok <- await_healthy(container, 60), do: fun.(container)
      stopped = if match?({:error, _}, result), do: :ok, else: stop(container)
      with :ok <- HelperContainer.remove(container), :ok <- stopped, do: result
    end
  end

  defp start(deployment, server, env) do
    body = %{
      "Image" => SpecBuilder.image_spec(deployment).image,
      "Env" => env,
      "Labels" => %{"homelab.helper" => Helpers.setup()},
      "Healthcheck" => %{
        "Test" => Roles.template(:server).health_check["test"],
        "Interval" => 1_000_000_000,
        "Timeout" => 5_000_000_000,
        "Retries" => 60
      },
      "HostConfig" => %{"Mounts" => mounts(deployment), "NetworkMode" => "none"}
    }

    with {:ok, %{"Id" => id}} <-
           Client.post("/containers/create?name=#{container_name(server)}", body),
         {:ok, _} <- Client.post("/containers/#{id}/start") do
      {:ok, id}
    else
      {:error, reason} ->
        _ = HelperContainer.remove(container_name(server))
        {:error, {:stalwart_not_started, reason}}
    end
  end

  defp await_healthy(container, tries) do
    case Client.get("/containers/#{container}/json") do
      {:ok, %{"State" => %{"Health" => %{"Status" => "healthy"}}}} ->
        :ok

      {:ok, %{"State" => %{"Status" => "running"}}} when tries > 0 ->
        Process.sleep(Application.get_env(:homelab, :mail_setup_poll_ms, 1_000))
        await_healthy(container, tries - 1)

      {:ok, %{"State" => %{"Status" => status}}} ->
        {:error, {:stalwart_not_healthy, status}}

      {:error, reason} ->
        {:error, {:stalwart_not_healthy, reason}}
    end
  end

  # It writes its database out when it is asked to stop.
  defp stop(container) do
    case Client.post("/containers/#{container}/stop?t=30") do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:stalwart_not_stopped, reason}}
    end
  end
end
