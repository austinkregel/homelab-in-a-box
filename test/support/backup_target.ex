defmodule Homelab.BackupTarget do
  @moduledoc """
  Points a test at a real local-disk backup destination in a temporary directory, and at a
  daemon whose volumes are directories beside it (`Homelab.BackupDaemon`).

  The archive engine is the real one, writing to a real directory.
  """

  import Ecto.Query
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Homelab.BackupDaemon
  alias Homelab.Backups.Destination
  alias Homelab.Backups.Keys
  alias Homelab.Backups.TargetConfig
  alias Homelab.Deployments.{Deployment, SpecBuilder}
  alias Homelab.Mocks.Orchestrator
  alias Homelab.Repo
  alias Homelab.Settings

  @doc """
  Configures a local-disk destination and a recovery key, and returns the paths so a test
  can inspect what was written. `daemon: false` leaves the app's Docker client as it is.
  """
  def configure_local(opts \\ []) do
    %{base: base, secrets: secrets} = use_secrets_dir()
    root = Path.join(base, "backups")
    File.mkdir_p!(root)

    keys = TargetConfig.settings_keys()
    Settings.set(keys.kind, "local_disk", category: "backups")
    Settings.set(keys.root, root, category: "backups")
    Settings.set(keys.compression, Keyword.get(opts, :compression, "none"), category: "backups")

    # As choosing it in Settings does.
    {:ok, _, _} = Destination.accept()
    Keys.ensure!()

    on_exit(fn ->
      for key <- [keys.kind, keys.root, keys.compression, "backup_destinations_marked"],
          do: Settings.evict(key)
    end)

    if Keyword.get(opts, :daemon, true), do: use_daemon(base)

    %{base: base, secrets: secrets, backup_root: root}
  end

  @doc """
  Confirms the recovery key in use as stored off this machine, without which no app counts
  as protected. A test with no destination gets a key of its own first.
  """
  def confirm_recovery_key do
    if System.get_env("HOMELAB_SECRETS_DIR") == nil, do: use_secrets_dir()
    Keys.ensure!()
    :ok = Keys.mark_escrowed()
    on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
  end

  defp use_secrets_dir do
    base = Path.join(System.tmp_dir!(), "hiab-bt-#{System.unique_integer([:positive])}")
    secrets = Path.join(base, "secrets")
    File.mkdir_p!(secrets)

    previous = System.get_env("HOMELAB_SECRETS_DIR")
    System.put_env("HOMELAB_SECRETS_DIR", secrets)

    on_exit(fn ->
      if previous,
        do: System.put_env("HOMELAB_SECRETS_DIR", previous),
        else: System.delete_env("HOMELAB_SECRETS_DIR")

      File.rm_rf(base)
    end)

    %{base: base, secrets: secrets}
  end

  defp use_daemon(base) do
    start_supervised!({BackupDaemon, base})
    previous = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, BackupDaemon)
    on_exit(fn -> Application.put_env(:homelab, :docker_client, previous) end)
  end

  @doc "Removes the destination so a backup has nowhere configured to go."
  def unconfigure do
    keys = TargetConfig.settings_keys()

    for key <- [keys.kind, keys.root] do
      Settings.delete(key)
      Settings.evict(key)
    end

    :ok
  end

  @doc """
  Writes `files` into the volume of the one app deployed from the template `slug`, and
  returns the directory that stands for that volume.
  """
  def seed_service!(slug, files) do
    deployment =
      Deployment
      |> join(:inner, [d], t in assoc(d, :app_template))
      |> where([_d, t], t.slug == ^slug)
      |> preload([:tenant, :app_template])
      |> Repo.one!()

    [%{source: volume}] = SpecBuilder.volumes(deployment)
    dir = BackupDaemon.put_source(volume)
    if deployment.external_id, do: run_container(deployment)

    for {name, contents} <- files do
      path = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end

    dir
  end

  @doc "Has the orchestrator mock answer for the deployment's container: running, as configured."
  def run_container(%Deployment{external_id: id} = deployment) do
    volumes = deployment |> Repo.preload([:tenant, :app_template]) |> SpecBuilder.volumes()

    Orchestrator
    |> Mox.stub(:mounts, fn ^id -> {:ok, volumes} end)
    |> Mox.stub(:pause_record, fn ^id -> {:ok, %{"id" => id, "running" => true}} end)
    |> Mox.stub(:pause, fn %{"id" => ^id} -> :ok end)
    |> Mox.stub(:resume, fn %{"id" => ^id} -> :ok end)
  end
end
