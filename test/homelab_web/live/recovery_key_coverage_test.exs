defmodule HomelabWeb.RecoveryKeyCoverageTest do
  @moduledoc """
  An app whose backups need a recovery key that is not confirmed as stored off this machine
  is shown as unprotected, with what to do about it. Its backups run, and can be restored.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Coverage, Instance, Keys}
  alias Homelab.BackupTarget
  alias Homelab.Deployments.Readiness
  alias Homelab.Notifications.Notification
  alias Homelab.Repo
  alias Homelab.Settings

  @settings "/settings?section=backups"

  setup :set_mox_global

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    BackupTarget.configure_local()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})

    on_exit(fn ->
      for key <- ~w(backup_recovery_key_escrowed backup_recovery_key_asked_again),
          do: Settings.evict(key)
    end)

    apps =
      for {name, slug} <- [{"Notes", "notes"}, {"Photos", "photos"}, {"Wiki", "wiki"}] do
        template = insert(:app_template, name: name, slug: slug)
        app = insert(:deployment, app_template: template, external_id: nil)
        BackupTarget.seed_service!(slug, %{"a.txt" => "data"})
        {:ok, %{status: :completed}} = back_up(app)
        app
      end

    %{apps: apps, app: hd(apps)}
  end

  defp back_up(app), do: Backups.execute_backup(insert(:backup_job, deployment: app))

  defp confirmation(:never), do: :ok

  # What a version that did not record which key was confirmed left.
  defp confirmation(:again) do
    {:ok, _} = Settings.set("backup_recovery_key_escrowed", "true", category: "backups")
    :ok
  end

  defp confirmation(:given), do: Keys.mark_escrowed()

  defp states, do: Backups.coverage() |> Enum.map(& &1.state) |> Enum.uniq()

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "a confirmed key leaves the apps protected, and nothing to do", ctx do
    confirmation(:given)
    assert states() == [:protected]

    view = open(ctx.conn, ~p"/backups")
    assert has_element?(view, "#coverage-count", "3 of 3 protected")
    refute has_element?(view, "#coverage-recovery-key")

    view = open(ctx.conn, ~p"/deployments/#{ctx.app.id}?tab=volumes")
    assert has_element?(view, "#volumes-named-count", "1 of 1 protected")
    refute has_element?(view, "#volumes-recovery-key")
  end

  for {confirmation, title, notifications} <- [
        {:never, "Not protected: store the recovery key", []},
        {:again, "Not protected: confirm the recovery key", [1]}
      ] do
    describe "a key whose confirmation was given #{confirmation}" do
      setup do: confirmation(unquote(confirmation))

      test "leaves no app and no mount protected", ctx do
        assert states() == [:unprotected]
        assert [%{state: :unprotected}] = mounts = Backups.mount_coverage(ctx.app)
        assert Coverage.state(mounts) == :unprotected
      end

      test "is what the Backups page says to settle", ctx do
        view = open(ctx.conn, ~p"/backups")

        assert has_element?(view, "#coverage-count", "0 of 3 protected")
        assert has_element?(view, "#coverage-#{ctx.app.id} .hl-pill.hl-error", "Unprotected")
        assert has_element?(view, "#coverage-recovery-key strong", unquote(title))
        assert has_element?(view, "#coverage-recovery-key a[href='#{@settings}']")

        # What was backed up, and when, is as true as before.
        refute has_element?(view, "#coverage-#{ctx.app.id}", "No successful run")
        [job] = Backups.list_backup_jobs_for_deployment(ctx.app.id)
        assert has_element?(view, "#restore-#{job.id}", "Restore…")
      end

      test "is what the app's Volumes tab says to settle", ctx do
        view = open(ctx.conn, ~p"/deployments/#{ctx.app.id}?tab=volumes")

        assert has_element?(view, "#volume-mount-0-state", "Unprotected")
        assert has_element?(view, "#volumes-named-count", "0 of 1 protected")
        assert has_element?(view, "#volumes-recovery-key strong", unquote(title))
        assert has_element?(view, "#volumes-recovery-key a[href='#{@settings}']")
      end

      test "is what production readiness says to settle", ctx do
        check = Enum.find(Readiness.checks(ctx.app), &(&1.key == :backups))
        assert %{status: :gap, detail: detail, fix_path: @settings} = check
        assert detail =~ "recovery key"

        view = open(ctx.conn, ~p"/deployments/#{ctx.app.id}")
        view |> element("#readiness-fix-backups", "Fix in Settings") |> render_click()
        assert_redirect(view, @settings)
      end

      test "stops no backup and no restore", ctx do
        assert {:ok, %BackupJob{status: :completed} = job} = back_up(ctx.app)
        assert Backups.check_restorable(job) == :ok
        assert {:ok, _restore} = Backups.request_restore(job.id)
      end

      test "sends an administrator one notification at most, however many apps there are" do
        insert(:user, role: :admin)

        for _ <- 1..2 do
          Instance.ask_to_confirm_again()
          assert states() == [:unprotected]
        end

        sent = Notification |> Repo.all() |> Enum.frequencies_by(& &1.user_id)
        assert sent |> Map.values() |> Enum.uniq() == unquote(notifications)
      end
    end
  end

  for {what, damage, title} <- [
        {"gone", quote(do: &File.rm!/1), "Not protected: the recovery key is missing"},
        {"damaged", quote(do: &File.write!(&1, "no key")),
         "Not protected: the recovery key is unreadable"}
      ] do
    test "a confirmed key that is #{what} leaves no app protected", ctx do
      confirmation(:given)
      unquote(damage).(Keys.key_path())

      assert states() == [:unprotected]
      view = open(ctx.conn, ~p"/backups")
      assert has_element?(view, "#coverage-recovery-key strong", unquote(title))
    end
  end

  test "the Backups page follows a confirmation given while it is open", ctx do
    view = open(ctx.conn, ~p"/backups")
    assert has_element?(view, "#coverage-recovery-key")

    :ok = Keys.mark_escrowed()
    render_async(view)

    assert has_element?(view, "#coverage-count", "3 of 3 protected")
    refute has_element?(view, "#coverage-recovery-key")
  end

  test "an app that keeps nothing needs no key", ctx do
    for job <- Repo.all(BackupJob), do: Repo.delete!(job)
    for app <- ctx.apps, do: Repo.delete!(app)
    template = insert(:app_template, name: "Whoami", volumes: [])
    app = insert(:deployment, app_template: template)

    assert states() == [:nothing]
    refute has_element?(open(ctx.conn, ~p"/backups"), "#coverage-recovery-key")

    view = open(ctx.conn, ~p"/deployments/#{app.id}?tab=volumes")
    refute has_element?(view, "#volumes-recovery-key")
  end

  test "a member reads why, without a link to a page that is closed to them", ctx do
    conn = log_in_user(build_conn(), insert(:user, role: :member))

    view = open(conn, ~p"/backups")
    assert has_element?(view, "#coverage-recovery-key", "Not protected")
    refute has_element?(view, "#coverage-recovery-key a")

    view = open(conn, ~p"/deployments/#{ctx.app.id}?tab=volumes")
    assert has_element?(view, "#volumes-recovery-key", "Not protected")
    refute has_element?(view, "#volumes-recovery-key a")
  end
end
