defmodule Homelab.Backups.FailureTest do
  use ExUnit.Case, async: true

  alias Homelab.Backups.Failure

  describe "describe/1" do
    test "names the condition rather than the term" do
      described = Failure.describe(:no_target_configured)

      assert described.summary =~ "No backup destination is configured"
      refute described.summary =~ ":no_target_configured"
      assert described.fix =~ "Settings"
    end

    test "names what a half-configured destination is still missing" do
      described =
        Failure.describe({:missing_settings, ["backup_s3_bucket", "backup_s3_endpoint"]})

      assert described.fix =~ "backup_s3_bucket"
      assert described.fix =~ "backup_s3_endpoint"
    end

    test "a row from before the archive engine says so, rather than failing obscurely" do
      described = Failure.describe(:no_archive_manifest)

      assert described.summary =~ "no archive"
      assert described.fix =~ "new backup"
    end

    test "keeps the original term as detail" do
      described = Failure.describe({:volume_missing, "plex-config"})

      assert described.summary =~ "plex-config"
      assert described.detail =~ ":volume_missing"
    end

    test "surfaces the last thing a helper printed as the next thing to look at" do
      described =
        Failure.describe({:helper_failed, 1, "+ mv a b\nmv: can't rename 'a': I/O error\n"})

      assert described.summary =~ "app's files failed"
      assert described.fix == "mv: can't rename 'a': I/O error"
    end

    # Every reason a backup or a restore of an app's files can end with.
    test "says something of its own for each reason, naming what it is about" do
      unexplained = Failure.describe({:something_new, 1}).summary

      for {reason, named} <- [
            {{:backup_root_not_mounted, "/backups"}, ["/backups"]},
            {:no_mounts, []},
            {{:nothing_to_back_up, ["/media", "/tmp"]}, ["/media, /tmp"]},
            {{:mounts_unreadable, :odd}, []},
            {{:unsupported_mount, "/x", "npipe"}, ["/x", "npipe"]},
            {{:mount_holds_docker, "/host", "/"}, ["/host is / on the host"]},
            {{:mount_inside_volume, "vol", "sub"}, ["vol", "sub"]},
            {{:file_mounted_inside, "/config", "/srv/a/file"}, ["/config", "/srv/a/file"]},
            {{:unknown_filesystem, "/m", "/mnt/m", "fuse.mergerfs"}, ["/mnt/m", "fuse.mergerfs"]},
            {{:share_not_mounted, "/m", "/mnt/m"}, ["/m", "/mnt/m"]},
            {{:filesystem_changed, "/m", "/mnt/m", "xfs", "ext4"}, ["/mnt/m", "xfs", "ext4"]},
            {{:nothing_mounted, "/m/disk", "/mnt/m/disk"}, ["/mnt/m/disk"]},
            {{:files_missed, "/data", 10, 9}, ["/data had 10", "9 were read"]},
            {:tar_incomplete, []},
            {:tar_malformed, []},
            {{:busy, :release}, ["deploy"]},
            {{:busy, :backup}, ["backup"]},
            {{:cannot_pause, {:on_another_node, ["n2"]}}, ["another node"]},
            {{:cannot_pause, :node_unknown}, ["which node"]},
            {{:cannot_pause, {:cannot_pause_service_mode, "Global"}}, ["Global"]},
            {{:cannot_pause, :odd}, []},
            {{:not_paused, "abc", :odd}, []},
            {{:image_pull_failed, :odd}, ["alpine"]},
            {{:create_failed, :odd}, []},
            {{:written_elsewhere, "S3"}, ["S3"]},
            {:no_mounts_recorded, []},
            {:restore_in_flight, []},
            {{:restore_mount_missing, "/data"}, ["/data"]},
            {{:restore_mount_skipped, "/data", :network}, ["/data"]},
            {{:restore_kind_changed, "/a", "file", "dir"}, ["/a is a file", "a folder"]},
            {{:restore_in_use, ["sonarr", "radarr"]}, ["sonarr, radarr"]},
            {{:restore_files_missed, "/data", 5, 4}, ["/data has 5", "4 were"]},
            {{:restore_not_undone, :a, :b}, ["stays"]}
          ] do
        %{summary: summary, fix: fix} = Failure.describe(reason)
        refute summary == unexplained, "nothing is said about #{inspect(reason)}"
        for name <- named, do: assert("#{summary} #{fix}" =~ name)
      end
    end

    test "says Docker is unreachable wherever in a run that happened" do
      down = {:connection_error, :econnrefused}

      for reason <- [
            down,
            {:mounts_unreadable, down},
            {:cannot_pause, down},
            {:image_inspect_failed, down},
            {:create_failed, down},
            {:start_failed, down},
            {:wait_failed, down},
            {:logs_failed, down}
          ] do
        assert Failure.describe(reason).summary == "HIAB could not reach Docker."
      end
    end

    test "tells two versions of HIAB apart only when they have different numbers" do
      assert Failure.describe({:backup_newer, "0.2.0", "0.1.0"}).summary ==
               "The backup was made by a newer HIAB (0.2.0) than this one (0.1.0)."

      assert Failure.describe({:backup_newer, "0.1.0", "0.1.0"}).summary ==
               "The backup was made by a newer HIAB."
    end

    test "distinguishes the integrity failures from each other" do
      assert Failure.describe({:frame_tampered, 3}).summary =~ "Chunk 3"
      assert Failure.describe({:frame_truncated, 4}).summary =~ "incomplete"
      assert Failure.describe({:frame_out_of_order, 1, 2}).summary =~ "out of order"
      assert Failure.describe({:frame_count_mismatch, 10, 9}).summary =~ "9 of 10"
      assert Failure.describe(:key_mismatch).summary =~ "different recovery key"
    end

    test "an unconfigured root explains itself, so its own text is the summary" do
      raised =
        assert_raise ArgumentError, fn ->
          Homelab.Backups.Targets.LocalDisk.root!(%{})
        end

      described = Failure.describe(Exception.message(raised))
      assert described.summary =~ "No backup root is configured"
    end

    test "an exception struct is described by its message" do
      described = Failure.describe(%RuntimeError{message: "something specific went wrong"})

      assert described.summary == "something specific went wrong"
    end

    test "an unrecognised term still produces something sayable" do
      described = Failure.describe({:something_new, %{a: 1}})

      assert described.summary == "It stopped on an error HIAB has no explanation for."
      assert described.detail =~ ":something_new"
    end
  end

  describe "to_message/1 and from_message/1" do
    test "round-trips summary, fix and detail" do
      message = Failure.to_message({:volume_missing, "plex-config"})
      parsed = Failure.from_message(message)

      assert parsed.summary =~ "plex-config"
      assert parsed.fix =~ "Deploy the app"
      assert parsed.detail =~ ":volume_missing"
    end

    test "round-trips a failure that has no fix" do
      message = Failure.to_message(%RuntimeError{message: "plain failure"})
      parsed = Failure.from_message(message)

      assert parsed.summary == "plain failure"
      assert parsed.detail =~ "RuntimeError"
    end

    # Rows written before this existed hold a bare inspected term. They must still
    # render rather than crashing the page that finally shows them.
    test "tolerates a legacy row holding only an inspected term" do
      parsed = Failure.from_message(~s({:some_old_reason, "written before this existed"}))

      assert parsed.summary == ~s({:some_old_reason, "written before this existed"})
      assert parsed.fix == nil
    end

    test "tolerates no reason at all" do
      parsed = Failure.from_message(nil)

      assert parsed.summary =~ "No reason was recorded"
      assert parsed.detail == ""
    end
  end
end
