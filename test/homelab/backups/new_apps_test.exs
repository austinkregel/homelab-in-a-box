defmodule Homelab.Backups.NewAppsTest do
  @moduledoc """
  A backup of an app can only be restored after losing the machine when HIAB's own backup
  knows the app. So the first backup of a new one has HIAB back itself up.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{Instance, Keys, TargetConfig}
  alias Homelab.Backups.Instance.Backup
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    target = BackupTarget.configure_local()
    :ok = Keys.mark_escrowed()
    on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
    target
  end

  # Of a backup that was made while HIAB had what it has now.
  defp hiab_backed_up!(attrs \\ []) do
    {:ok, _target, config} = TargetConfig.resolve()

    Repo.insert!(
      struct!(
        %Backup{
          status: :completed,
          trigger: :scheduled,
          scheduled_at: ~U[2026-12-01 04:00:00Z],
          started_at: ~U[2026-12-01 04:00:00Z],
          completed_at: ~U[2026-12-01 04:00:10Z],
          destination: TargetConfig.place(config),
          target_kind: "local_disk",
          archive_key: "_homelab/20261201T040000Z-1-0a0b0c0d",
          archive_state: :present,
          manifest: %{}
        },
        attrs
      )
    )
  end

  defp app!(slug, added) do
    app = insert(:deployment, app_template: insert(:app_template, slug: slug))
    app = app |> Ecto.Changeset.change(inserted_at: added) |> Repo.update!()
    BackupTarget.seed_service!(slug, %{"a.txt" => slug})
    app
  end

  defp back_up!(app) do
    job = insert(:backup_job, deployment: app, status: :pending)
    {:ok, %{status: :completed}} = Backups.execute_backup(job)
  end

  @before ~N[2026-11-30 12:00:00]
  @since ~N[2026-12-02 12:00:00]

  test "one that HIAB's backup knows leaves it at that" do
    hiab_backed_up!()
    "notes" |> app!(@before) |> back_up!()
    assert Instance.list_pending() == []
  end

  test "one added since queues a backup of HIAB, once it has one itself" do
    hiab_backed_up!()
    app = app!("notes", @since)
    assert Instance.list_pending() == []

    back_up!(app)
    assert [%{trigger: :scheduled}] = Instance.list_pending()
  end

  test "several at once queue one" do
    hiab_backed_up!()
    apps = for slug <- ~w(notes photos recipes), do: app!(slug, @since)
    Enum.each(apps, &back_up!/1)
    assert [_one] = Instance.list_pending()
  end

  test "one queues it when HIAB has no backup yet, or none that could be restored" do
    app = app!("notes", @before)
    back_up!(app)
    assert [first] = Instance.list_pending()

    for attrs <- [
          [archive_state: :missing],
          [archive_state: :damaged],
          [archive_state: :other_key],
          [archive_state: :no_manifest],
          [destination: "/mnt/another"],
          [status: :failed]
        ] do
      Repo.delete_all(Backup)
      hiab_backed_up!(attrs)
      back_up!(app)
      assert [%{trigger: :scheduled}] = Instance.list_pending(), inspect(attrs)
    end

    assert first.trigger == :scheduled
  end

  test "none queues it while the schedule is off, or HIAB is not ready" do
    hiab_backed_up!()
    app = app!("notes", @since)

    {:ok, _} = Instance.put_schedule(%{enabled: false})
    back_up!(app)
    assert Instance.list_pending() == []

    {:ok, _} = Instance.put_schedule(%{enabled: true})
    Settings.set("backup_recovery_key_escrowed", "true", category: "backups")
    back_up!(app)
    assert Instance.list_pending() == []
  end

  # Its dump was made before the app was there.
  test "one that is backed up while HIAB is queues the next" do
    DumpDaemon.use!("a dump")
    {:ok, backup} = Instance.request_backup()
    {:ok, running} = Instance.start_run(backup)
    app = app!("notes", NaiveDateTime.add(NaiveDateTime.utc_now(:second), 1, :hour))

    # The app's own run needs the other stand-in for Docker.
    insert(:backup_job,
      deployment: app,
      status: :completed,
      archive_key: "notes/20261231T000000Z-1-0a0b0c0d"
    )

    {:ok, %{status: :completed}} = Instance.run(running)
    assert [%{trigger: :scheduled} = next] = Instance.list_pending()

    app |> Ecto.Changeset.change(inserted_at: @before) |> Repo.update!()
    {:ok, running} = Instance.start_run(next)
    {:ok, %{status: :completed}} = Instance.run(running)
    assert Instance.list_pending() == []
  end
end
