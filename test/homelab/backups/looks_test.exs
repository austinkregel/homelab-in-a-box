defmodule Homelab.Backups.LooksTest do
  @moduledoc """
  Looks at a destination that is slow or does not answer: how long one can take, what is
  known after it, and how many there are at once.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Inventory, Looks, TargetConfig}
  alias Homelab.{BackupTarget, FakeS3, Repo, Settings}

  @moduletag :capture_log

  setup :set_mox_global

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    target = BackupTarget.configure_local()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
    app = insert(:deployment, app_template: insert(:app_template, slug: "vault"))
    BackupTarget.seed_service!("vault", %{"a.txt" => "vault"})
    Map.put(target, :app, app)
  end

  defp back_up!(app) do
    job = insert(:backup_job, deployment: app, status: :pending)
    {:ok, %{status: :completed} = job} = Backups.execute_backup(job)
    job
  end

  defp state(job), do: Repo.get(BackupJob, job.id).archive_state

  defp start_looks!(limit) do
    name = :"looks_#{System.unique_integer([:positive])}"
    start_supervised!({Looks, name: name, limit: limit})
  end

  # An S3 that says to this process when it is asked for a listing, and gives it when told.
  defp held_s3! do
    test = self()
    s3 = FakeS3.start!()
    :ok = FakeS3.configure!(s3)

    FakeS3.refuse(s3, fn method, key ->
      if method == "GET" and key == "" do
        send(test, {:listing, self()})

        receive do
          :go -> :ok
        end
      end

      false
    end)

    s3
  end

  defp let_go do
    assert_receive {:listing, answering}, 5_000
    send(answering, :go)
  end

  describe "the time limit" do
    test "ends a look, after which the states are not known and the next can run", ctx do
      job = back_up!(ctx.app)
      looks = start_looks!(300)

      # It takes the connection, and never answers.
      {:ok, silent} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(silent)
      :ok = FakeS3.configure!(%{FakeS3.start!() | endpoint: "http://127.0.0.1:#{port}"})

      assert Looks.next(looks) == {:error, :destination_too_slow}
      assert state(job) == :unchecked

      Settings.set(TargetConfig.settings_keys().kind, "local_disk", category: "backups")
      assert {:ok, [_archive]} = Looks.next(looks)
      assert state(job) == :present
    end

    test "asks a folder that took too long whether it answers", ctx do
      looks = start_looks!(0)
      assert Looks.next(looks) == {:error, :destination_too_slow}
      root = ctx.backup_root
      assert %{silent: {^root, asking}} = :sys.get_state(looks)
      down = Process.monitor(asking)
      assert_receive {:DOWN, ^down, :process, _, _}
    end

    test "leaves a folder that does not answer alone until it does", ctx do
      job = back_up!(ctx.app)
      looks = start_looks!(300)
      held = spawn(fn -> receive do: (:answered -> :ok) end)
      silent = {ctx.backup_root, held}
      :sys.replace_state(looks, &%{&1 | silent: silent})

      assert Looks.next(looks) == {:error, :destination_silent}
      assert state(job) == :unchecked
      assert :sys.get_state(looks).silent == silent

      # Another destination is not this folder.
      other = Path.join(ctx.base, "other")
      File.mkdir_p!(other)
      Settings.set(TargetConfig.settings_keys().root, other, category: "backups")
      assert Looks.next(looks) == {:ok, []}

      Settings.set(TargetConfig.settings_keys().root, ctx.backup_root, category: "backups")
      down = Process.monitor(held)
      send(held, :answered)
      assert_receive {:DOWN, ^down, :process, _, _}
      assert {:ok, [_archive]} = Looks.next(looks)
      assert state(job) == :present
    end
  end

  test "however many ask while one runs, one more runs" do
    held_s3!()
    first = Task.async(&Inventory.look/0)
    assert_receive {:listing, answering}, 5_000

    others = for _ <- 1..100, do: Task.async(&Inventory.look/0)
    wait_until_asked(100)
    send(answering, :go)
    assert {:ok, []} = Task.await(first)

    let_go()
    assert [{:ok, []}] = others |> Task.await_many() |> Enum.uniq()
    refute_received {:listing, _one_more}
  end

  defp wait_until_asked(count),
    do: unless(length(:sys.get_state(Looks).waiting) == count, do: wait_until_asked(count))

  test "a page that is told of a hundred changes reads the repository once more", ctx do
    held_s3!()
    {:ok, view, _html} = live(ctx.conn, ~p"/backups")
    assert_receive {:listing, answering}, 5_000

    for _ <- 1..100, do: Backups.announce_job_change(ctx.app.id)
    _ = render(view)
    send(answering, :go)
    let_go()

    render_async(view, 5_000)
    render_async(view, 5_000)
    assert has_element?(view, "#repository-empty")
    refute_received {:listing, _one_more}
  end
end
