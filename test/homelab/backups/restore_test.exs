defmodule Homelab.Backups.RestoreTest do
  @moduledoc """
  What a restore refuses before it touches an app. Putting the files back is in
  `Homelab.Backups.AppDataDaemonTest`, on a real daemon.
  """
  use ExUnit.Case, async: false

  alias Homelab.BackupDaemon
  alias Homelab.Backups.Restore

  defp archived(path, kind \\ "dir", index \\ 0),
    do: %{"index" => index, "path" => path, "kind" => kind, "entries" => 3}

  defp part(path, attrs \\ %{}) do
    Map.merge(
      %{index: 5, path: path, kind: :dir, type: "volume", source: "now", inside: []},
      attrs
    )
  end

  defp plan(parts, skipped \\ []), do: %{parts: parts, skipped: skipped}

  describe "match/2" do
    test "pairs by path, with the archive's index and the app's present source" do
      manifest = %{"mounts" => [archived("/a", "dir", 0), archived("/b", "dir", 1)]}
      b = part("/b", %{type: "bind", source: "/srv/b", inside: ["drive"]})

      assert {:ok, [first, second]} = Restore.match(manifest, plan([b, part("/a")]))
      assert %{"path" => "/a", "index" => 0, "source" => "now", "entries" => 3} = first

      assert %{"path" => "/b", "index" => 1, "source" => "/srv/b", "inside" => ["drive"]} =
               second
    end

    test "leaves a mount the app has gained since alone" do
      assert {:ok, [%{"path" => "/a"}]} =
               Restore.match(%{"mounts" => [archived("/a")]}, plan([part("/a"), part("/new")]))
    end

    test "refuses what has nowhere to go back to" do
      manifest = %{"mounts" => [archived("/a")]}

      assert Restore.match(manifest, plan([part("/other")])) ==
               {:error, {:restore_mount_missing, "/a"}}

      assert Restore.match(manifest, plan([], [%{path: "/a", reason: :network}])) ==
               {:error, {:restore_mount_skipped, "/a", :network}}

      assert Restore.match(manifest, plan([part("/a", %{kind: :file})])) ==
               {:error, {:restore_kind_changed, "/a", "dir", "file"}}
    end

    test "refuses an archive that says nothing about mounts" do
      assert Restore.match(%{"frames" => 2}, plan([part("/a")])) == {:error, :no_mounts_recorded}
      assert Restore.match(%{"mounts" => []}, plan([])) == {:error, :no_mounts_recorded}
    end
  end

  describe "check_not_in_use/1" do
    setup do
      base = Path.join(System.tmp_dir!(), "hiab-restore-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(base) end)
      start_supervised!({BackupDaemon, base})
      Process.put(:docker_client, BackupDaemon)
      :ok
    end

    defp running(mounts),
      do: BackupDaemon.put_running([%{"Id" => "c", "Names" => ["/other"], "Mounts" => mounts}])

    defp bind(source, rw \\ true), do: %{"Type" => "bind", "Source" => source, "RW" => rw}

    @folder [%{"type" => "bind", "source" => "/srv/media/books"}]
    @in_use {:error, {:restore_in_use, ["other"]}}

    test "refuses while a container can write to the folder, one inside it, or one around it" do
      for source <- ["/srv/media/books", "/srv/media/books/new", "/srv/media"] do
        running([bind(source)])
        assert Restore.check_not_in_use(@folder) == @in_use
      end
    end

    test "allows one that only reads it, or has a folder beside it" do
      running([bind("/srv/media/books", false), bind("/srv/media/books-old")])
      assert Restore.check_not_in_use(@folder) == :ok
    end

    test "refuses while a container has the same volume" do
      volume = %{"Type" => "volume", "Name" => "data", "Source" => "/x", "RW" => true}
      running([volume])

      assert Restore.check_not_in_use([%{"type" => "volume", "source" => "data"}]) == @in_use
      assert Restore.check_not_in_use([%{"type" => "volume", "source" => "other"}]) == :ok
    end
  end
end
