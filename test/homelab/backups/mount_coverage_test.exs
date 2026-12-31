defmodule Homelab.Backups.MountCoverageTest do
  @moduledoc """
  What the app says about each mount's backups, from what is already recorded, and what the
  operator can change about it.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{Coverage, Mount}
  alias Homelab.BackupTarget
  alias Homelab.Services.ActivityLog

  setup do: BackupTarget.confirm_recovery_key()

  defp app(volumes),
    do: insert(:deployment, app_template: build(:app_template, name: "Plex", volumes: volumes))

  defp folder(path, source),
    do: %{"container_path" => path, "source" => source, "type" => "bind"}

  defp seen(deployment, path, source, attrs) do
    Repo.insert!(
      struct!(
        %Mount{
          deployment_id: deployment.id,
          container_path: path,
          source: source,
          kind: :dir,
          storage: :disk,
          filesystem: "ext4"
        },
        attrs
      )
    )
  end

  defp states(deployment),
    do: for(mount <- Backups.mount_coverage(deployment), do: {mount.path, mount.state})

  test "a mount is protected by any restorable backup that holds it, from where it is now" do
    deployment = app([folder("/a", "/srv/a/"), folder("/b", "/srv/b"), folder("/c", "/srv/c")])

    insert(:backup_job,
      deployment: deployment,
      status: :completed,
      manifest: %{
        "mounts" => [
          %{"path" => "/a", "source" => "/srv/a"},
          %{"path" => "/b", "source" => "/srv/elsewhere"}
        ]
      }
    )

    assert states(deployment) == [{"/a", :protected}, {"/b", :unprotected}, {"/c", :unprotected}]
    assert deployment |> Backups.mount_coverage() |> Coverage.state() == :partial
  end

  test "with no restorable backup, whether any run has ended tells the two apart" do
    deployment = app([folder("/a", "/srv/a")])
    assert states(deployment) == [{"/a", :unprotected}]

    job = insert(:backup_job, deployment: deployment, status: :running)
    assert states(deployment) == [{"/a", :unprotected}]

    Repo.update!(Ecto.Changeset.change(job, status: :failed))
    assert states(deployment) == [{"/a", :never_succeeded}]
  end

  test "says why a mount is not backed up" do
    deployment =
      app([
        folder("/share", "/mnt/nas"),
        folder("/proc", "/proc"),
        folder("/device", "/dev/thing"),
        folder("/skip", "/srv/skip"),
        %{"container_path" => "/theirs", "source" => "theirs", "borrowed" => true}
      ])

    seen(deployment, "/share", "/mnt/nas", storage: :network, filesystem: "cifs")
    seen(deployment, "/proc", "/proc", storage: :memory, filesystem: "proc")
    seen(deployment, "/device", "/dev/thing", kind: :other)
    seen(deployment, "/skip", "/srv/skip", left_out: true)

    mounts = Backups.mount_coverage(deployment)
    assert Enum.all?(mounts, &(&1.state == :not_backed_up))

    assert Enum.map(mounts, & &1.reason) ==
             [:network, :memory, :not_files, :left_out, :borrowed]

    assert Coverage.state(mounts) == :nothing
  end

  test "a question needs an answer before anything else is said" do
    deployment = app([folder("/a", "/srv/a"), folder("/b", "/srv/b")])
    insert(:backup_job, deployment: deployment, status: :failed)
    seen(deployment, "/b", "/srv/b", storage: :network, question: :changed, found: "ext4")

    assert [%{state: :never_succeeded, question: nil}, %{state: :action_needed, question: row}] =
             Backups.mount_coverage(deployment)

    assert Mount.failure(row) == {:share_not_mounted, "/b", "/srv/b"}
    assert deployment |> Backups.mount_coverage() |> Coverage.state() == :action_needed
  end

  test "what was seen behind another folder says nothing about the one mounted now" do
    deployment = app([folder("/a", "/srv/new")])
    seen(deployment, "/a", "/srv/old", storage: :network, left_out: true)

    assert states(deployment) == [{"/a", :unprotected}]
  end

  describe "a filesystem inside a folder" do
    test "follows its folder" do
      deployment = app([folder("/app", "/srv/app"), folder("/b", "/srv/b")])
      seen(deployment, "/app/media", "/srv/app/media", storage: :network, filesystem: "nfs4")
      seen(deployment, "/app/run", "/srv/app/run", storage: :memory, filesystem: "tmpfs")

      assert [%{path: "/app", inside: nil}, media, %{path: "/b"}] =
               Backups.mount_coverage(deployment)

      assert %{path: "/app/media", inside: "/app", state: :not_backed_up, reason: :network} =
               media
    end

    test "is not listed under another mount of the app's, or in a folder left out" do
      hidden = app([folder("/app", "/srv/app"), folder("/app/media", "/srv/media")])
      seen(hidden, "/app/media/x", "/srv/app/media/x", [])
      assert Enum.map(states(hidden), &elem(&1, 0)) == ["/app", "/app/media"]

      out = app([folder("/app", "/srv/app")])
      seen(out, "/app", "/srv/app", left_out: true)
      seen(out, "/app/disk", "/srv/app/disk", [])
      assert Enum.map(states(out), &elem(&1, 0)) == ["/app"]
    end
  end

  describe "put_left_out/3" do
    test "works before any backup has run, tells the open pages and the activity feed" do
      deployment = app([folder("/a", "/srv/a")])
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic(deployment.id))
      id = deployment.id

      assert :ok = Backups.put_left_out(deployment, "/a", true)

      assert_receive {:backup_mounts_changed, ^id}
      assert [%{state: :not_backed_up, reason: :left_out}] = Backups.mount_coverage(deployment)

      assert Enum.any?(
               ActivityLog.recent(50),
               &(&1.message == "/a of Plex is left out of its backups" and
                   &1.metadata.deployment_id == id)
             )

      assert :ok = Backups.put_left_out(deployment, "/a", false)
      assert states(deployment) == [{"/a", :unprotected}]
    end

    test "keeps what is known of the same folder, and forgets what was another's" do
      deployment = app([folder("/a", "/srv/a"), folder("/b", "/srv/b")])
      seen(deployment, "/a", "/srv/a", storage: :network, filesystem: "cifs")
      seen(deployment, "/b", "/srv/old", storage: :network, filesystem: "cifs")

      for path <- ["/a", "/b"], do: assert(:ok = Backups.put_left_out(deployment, path, true))

      rows = Map.new(Repo.all(Mount), &{&1.container_path, &1})
      assert %{left_out: true, storage: :network, filesystem: "cifs"} = rows["/a"]
      assert %{left_out: true, source: "/srv/b", storage: nil, filesystem: nil} = rows["/b"]
    end

    test "refuses a path the app does not mount" do
      deployment = app([folder("/a", "/srv/a")])
      assert Backups.put_left_out(deployment, "/nope", true) == {:error, :not_found}
      assert Backups.confirm_mount(deployment, "/nope") == {:error, :not_found}
      assert Repo.all(Mount) == []
    end
  end
end
