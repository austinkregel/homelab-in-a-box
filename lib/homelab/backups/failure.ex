defmodule Homelab.Backups.Failure do
  @moduledoc """
  Turns a backup failure into something an operator can act on.

  A failed backup used to record `inspect(reason)` and nothing else — accurate, and no
  help to anyone deciding what to do about it. Worse, that string was never rendered
  anywhere, so the only way to see a reason was the flash that appeared for a few
  seconds after clicking the button.

  Each failure gets three parts, and all three are kept:

    * `summary` — the condition, in one sentence.
    * `fix` — the single next action, where there is an obvious one.
    * `detail` — the original term, for when the summary is not enough.
  """

  alias Homelab.Docker.HelperContainer

  @type described :: %{summary: String.t(), fix: String.t() | nil, detail: String.t()}

  @doc "Describes a failure reason."
  @spec describe(term()) :: described()
  def describe(reason) do
    reason |> classify() |> Map.put(:detail, detail(reason))
  end

  @doc """
  The form stored in `error_message`: summary, fix, then the original term.

  One column has to carry all three until runs are a table of their own, and losing
  the original term to make room for prose would trade one blind spot for another.
  """
  @spec to_message(term()) :: String.t()
  def to_message(reason) do
    %{summary: summary, fix: fix, detail: detail} = describe(reason)

    [summary, fix, detail]
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.join("\n\n")
  end

  @doc """
  Splits a stored message back into its parts for rendering.

  Tolerates rows written before this existed, which hold a bare inspected term: those
  come back as detail with no summary, which is exactly what they are.
  """
  @spec from_message(String.t() | nil) :: described()
  def from_message(nil), do: %{summary: "No reason was recorded.", fix: nil, detail: ""}

  def from_message(message) do
    case String.split(message, "\n\n", parts: 3) do
      [summary, fix, detail] -> %{summary: summary, fix: fix, detail: detail}
      [summary, detail] -> %{summary: summary, fix: nil, detail: detail}
      [only] -> %{summary: only, fix: nil, detail: ""}
    end
  end

  # -- classification --

  defp classify(:no_target_configured) do
    %{
      summary: "No backup destination is configured, so there is nowhere to write.",
      fix: "Choose a destination under Settings → Backups."
    }
  end

  defp classify({:missing_settings, keys}) do
    %{
      summary: "The backup destination is incomplete.",
      fix: "Still missing: #{Enum.join(keys, ", ")}."
    }
  end

  defp classify({:relative_backup_root, root}) do
    %{
      summary: "The backup root #{root} is not an absolute host path.",
      fix:
        "A relative path resolves against whatever directory this process runs in, " <>
          "which is not a place to keep backups."
    }
  end

  defp classify({:endpoint_not_an_address, endpoint}) do
    %{
      summary: "The S3 endpoint #{endpoint} does not start with https:// or http://.",
      fix: nil
    }
  end

  defp classify({:backup_root_not_mounted, root}) do
    %{
      summary:
        "The backup root #{root} is not mounted into HIAB's container, so backups written " <>
          "there would be deleted with it.",
      fix: "Mount a folder of the host's there, or choose one that is mounted."
    }
  end

  defp classify({:backup_disk_missing, root}) do
    %{
      summary:
        "#{root} does not have the file HIAB puts where its backups are, so the disk may not " <>
          "be mounted.",
      fix:
        "Mount the disk and restart HIAB. If this is the right folder, press Use this folder " <>
          "under Settings → Backups."
    }
  end

  defp classify({:unknown_target_kind, kind}) do
    %{
      summary: "#{inspect(kind)} is not a destination this instance knows how to write to.",
      fix: nil
    }
  end

  defp classify(:no_archive_manifest) do
    %{
      summary: "This run recorded no archive, so there is nothing to read back.",
      fix: "Take a new backup; this row predates the built-in archive engine."
    }
  end

  defp classify(:archive_missing) do
    %{
      summary: "This backup is not at the backup destination any more.",
      fix:
        "If it is at another one, choose that under Settings → Backups. Otherwise restore " <>
          "another backup."
    }
  end

  defp classify(:archive_damaged) do
    %{
      summary: "This backup is not the size it was written with, so a part of it is gone.",
      fix: "Restore another backup, and check the storage this one is on."
    }
  end

  defp classify({:written_elsewhere, destination}) do
    %{
      summary: "This backup was written to #{destination}, which is not the destination now.",
      fix: "Choose #{destination} under Settings → Backups to read it."
    }
  end

  # -- what the app keeps, and where (`Homelab.Backups.Contents`) --

  defp classify(:no_mounts) do
    %{
      summary: "This app has no volumes or folders, so there is nothing to back up.",
      fix: "Anything it should keep needs a mount under Volumes."
    }
  end

  defp classify({:nothing_to_back_up, paths}) do
    %{
      summary: "Everything this app mounts is left out of its backups.",
      fix: "Left out: #{Enum.join(paths, ", ")}. Volumes says why."
    }
  end

  defp classify({:volume_missing, name}) do
    %{summary: "The volume #{name} does not exist.", fix: "Deploy the app to create it."}
  end

  defp classify({:mounts_unreadable, {:connection_error, _}}), do: docker_unreachable()

  defp classify({:mounts_unreadable, _reason}) do
    %{summary: "Docker did not say what this app mounts in a form HIAB can read.", fix: nil}
  end

  defp classify({:unsupported_mount, path, type}) do
    %{summary: "HIAB cannot back up the #{type} mount at #{path}.", fix: leave_out_fix()}
  end

  defp classify({:mount_holds_docker, path, source}) do
    %{
      summary:
        "#{path} is #{source} on the host, which holds Docker's own data: every app's " <>
          "volumes and every image.",
      fix: "Mount only the folder this app needs, or leave it out of backups under Volumes."
    }
  end

  defp classify({:mount_inside_volume, name, relative}) do
    %{
      summary: "Something else is mounted at #{relative} inside the volume #{name}.",
      fix: "Unmount it, and mount it into the app as a folder of its own."
    }
  end

  defp classify({:file_mounted_inside, path, file}) do
    %{
      summary: "#{file}, in the folder behind #{path}, has something mounted on it.",
      fix: "Unmount it. A folder with a mounted file in it cannot be restored."
    }
  end

  defp classify({:unknown_filesystem, path, source, filesystem}) do
    %{
      summary:
        "#{path} is #{source} on a #{filesystem} filesystem, which could be this host's disk " <>
          "or a network share.",
      fix: "Say which under Volumes."
    }
  end

  defp classify({:share_not_mounted, path, source}) do
    %{
      summary:
        "#{path} is #{source}, which was a network share when HIAB last looked and is a " <>
          "folder on this host's disk now.",
      fix: "Mount the share again, or say under Volumes that the folder is this host's now."
    }
  end

  defp classify({:filesystem_changed, path, source, before, now}) do
    %{
      summary:
        "#{path} is #{source}, which was on a #{before} filesystem when HIAB last looked and " <>
          "is on #{now} now.",
      fix: "Mount what was there again, or say under Volumes that the folder has moved."
    }
  end

  defp classify({:nothing_mounted, path, source}) do
    %{
      summary:
        "#{path} is #{source}, which had a disk of its own mounted when HIAB last looked and " <>
          "has none now.",
      fix: "Mount the disk again, or say under Volumes that it is gone."
    }
  end

  defp classify({:files_missed, path, expected, read}) do
    %{
      summary: "#{path} had #{expected} files and folders, and #{read} were read.",
      fix: "Stop whatever else writes to that folder while the backup runs."
    }
  end

  defp classify(reason) when reason in [:tar_incomplete, :tar_malformed] do
    %{summary: "Docker stopped sending the app's files part way through.", fix: nil}
  end

  # -- stopping the app (`Homelab.Backups.Hold`) --

  defp classify({:busy, :release}) do
    %{
      summary: "A deploy of this app was running for over an hour.",
      fix: "Try again when the deploy has finished."
    }
  end

  defp classify({:busy, :backup}) do
    %{
      summary: "Another backup or restore had this app for over an hour.",
      fix: "Try again when it has finished."
    }
  end

  defp classify({:cannot_pause, {:on_another_node, _nodes}}) do
    %{
      summary: "This app runs on another node of the swarm, and its files are there.",
      fix: "HIAB backs up apps on the node it runs on."
    }
  end

  defp classify({:cannot_pause, :node_unknown}) do
    %{
      summary: "This app has no running task, so HIAB cannot tell which node its files are on.",
      fix: "Start the app first."
    }
  end

  defp classify({:cannot_pause, {:cannot_pause_service_mode, mode}}) do
    %{summary: "HIAB cannot stop a #{mode} Swarm service for a backup.", fix: nil}
  end

  defp classify({:cannot_pause, {:connection_error, _}}), do: docker_unreachable()

  defp classify({:cannot_pause, _reason}) do
    %{summary: "Docker did not say whether the app is running.", fix: nil}
  end

  defp classify({:not_paused, _id, _reason}) do
    %{summary: "The app could not be stopped, so its files were left alone.", fix: nil}
  end

  # -- the container the files are read and written through --

  defp classify({:image_pull_failed, _reason}) do
    %{
      summary: "Docker could not pull #{HelperContainer.image()}, which backups run in.",
      fix: "Check that this host can reach the image's registry."
    }
  end

  defp classify({:helper_failed, _status, output}) do
    %{summary: "Reading or writing the app's files failed.", fix: last_line(output)}
  end

  @helper_steps [:image_inspect_failed, :create_failed, :start_failed, :wait_failed, :logs_failed]

  defp classify({step, {:connection_error, _}}) when step in @helper_steps,
    do: docker_unreachable()

  defp classify({:create_failed, _reason}) do
    %{summary: "Docker could not mount the app's files for the backup.", fix: nil}
  end

  defp classify({:connection_error, _reason}), do: docker_unreachable()

  # -- HIAB's own backup (`Homelab.Backups.Instance`) --

  defp classify(:recovery_key_missing) do
    %{
      summary: "The recovery key is not on this machine any more, and backups need it.",
      fix:
        "Put it back as the file recovery_key in HIAB's secrets directory, or generate a new " <>
          "one under Settings → Backups."
    }
  end

  defp classify({:recovery_key_unreadable, _reason}) do
    %{
      summary: "The file with the recovery key is there, and HIAB cannot read a key from it.",
      fix:
        "Put the key back as the file recovery_key in HIAB's secrets directory, or generate a " <>
          "new one under Settings → Backups."
    }
  end

  defp classify(:recovery_key_not_stored) do
    %{
      summary: "The recovery key is not confirmed as stored off this machine.",
      fix: "Store it, then confirm that under Settings → Backups."
    }
  end

  defp classify(:recovery_key_confirm_again) do
    %{
      summary: "The recovery key has to be confirmed once more.",
      fix: "Compare it with the one you stored, then confirm it, under Settings → Backups."
    }
  end

  defp classify({:database_unanswered, message}) do
    %{summary: "HIAB's database did not answer.", fix: first_line(message)}
  end

  defp classify({:database_stopped, _message}) do
    %{
      summary: "HIAB's database stopped answering.",
      fix: "Check that it is running, then run this again."
    }
  end

  defp classify(:own_container_unknown) do
    %{
      summary: "HIAB could not tell which container it runs in, so it cannot dump its database.",
      fix: "Leave the hostname of HIAB's container as Docker sets it."
    }
  end

  defp classify({:postgres_image_unavailable, _image, {_step, {:connection_error, _}}}),
    do: docker_unreachable()

  defp classify({:postgres_image_unavailable, image, _reason}) do
    %{
      summary: "Docker could not pull #{image}, which HIAB's database is dumped with.",
      fix: "Check that this host can reach the image's registry."
    }
  end

  defp classify({step, {_step, {:connection_error, _}}})
       when step in [:postgres_tools_unavailable, :dump_failed],
       do: docker_unreachable()

  defp classify({:postgres_tools_unavailable, {:connection_error, _}}), do: docker_unreachable()

  defp classify({:postgres_tools_unavailable, _reason}) do
    %{summary: "Docker could not make the container HIAB's database is dumped in.", fix: nil}
  end

  defp classify({:dump_failed, {:helper_failed, _status, output}}) do
    %{summary: "Dumping HIAB's database failed.", fix: last_line(output)}
  end

  defp classify({:dump_failed, _reason}) do
    %{summary: "Dumping HIAB's database failed.", fix: nil}
  end

  defp classify({:dump_unreadable, _reason}) do
    %{summary: "Docker stopped sending the database dump part way through.", fix: nil}
  end

  # -- restoring HIAB itself (`Homelab.Backups.Instance.Restore`) --

  defp classify({:secrets_not_kept, dir}) do
    %{
      summary: "No volume is mounted at #{dir}, so the restored keys would be lost.",
      fix: "Mount the volume homelab-iab-secrets there, as docker-compose.prod.yml does."
    }
  end

  defp classify({:database_in_use, _count}) do
    %{
      summary: "Something else is connected to HIAB's database.",
      fix: "Stop HIAB, and anything else that uses this database, then run this again."
    }
  end

  defp classify({:database_not_hiabs, others}) do
    {named, rest} = Enum.split(others, 10)
    more = if rest == [], do: "", else: " and #{length(rest)} more"

    %{
      summary:
        "There is more in the database than HIAB's own tables: #{Enum.join(named, ", ")}#{more}.",
      fix: "Nothing was changed. Give HIAB a database of its own, with nothing in it."
    }
  end

  defp classify({:database_not_empty, found}) do
    found = Enum.map_join(found, ", ", fn {what, count} -> "#{what}: #{count}" end)

    %{
      summary: "This HIAB is in use, and a restore would replace what is in it (#{found}).",
      fix: "Restore into an empty database. docs/operations.md says how to start one."
    }
  end

  defp classify({:manifest_damaged, field}) do
    %{
      summary: "The file that says how to open the archive is damaged (#{field}).",
      fix: storage_fix()
    }
  end

  defp classify({:manifest_too_large, _bytes}) do
    %{
      summary: "The file that says how to open the archive is too large to be one of HIAB's.",
      fix: storage_fix()
    }
  end

  defp classify(:manifest_other_key) do
    %{summary: "It was made under another recovery key.", fix: nil}
  end

  defp classify(:wrong_key) do
    %{
      summary: "The recovery key you typed is not the one these backups were made under.",
      fix: "Type the key that was in use when they were made."
    }
  end

  defp classify({:manifest_newer, _version}) do
    %{
      summary: "A newer HIAB than this one made the archive.",
      fix: "Use the release of HIAB that made it, or a newer one."
    }
  end

  defp classify({:manifest_unreadable, message}) do
    %{
      summary: "The file that says how to open the archive could not be read.",
      fix: first_line(message)
    }
  end

  defp classify({:destination_unreadable, _reason}) do
    %{
      summary: "The backups at that destination could not be listed.",
      fix: "Check the address, the bucket and the credentials."
    }
  end

  defp classify({:no_instance_backups, place}) do
    %{
      summary: "There are no backups of HIAB at #{place}.",
      fix: "Check that this is where HIAB wrote them, and that a folder is mounted here."
    }
  end

  defp classify({:no_readable_instance_backups, _count}) do
    %{summary: "None of the backups of HIAB there can be read.", fix: storage_fix()}
  end

  defp classify(:nothing_typed) do
    %{summary: "There was no answer, so nothing was restored.", fix: "Run it in a terminal."}
  end

  defp classify(:not_an_instance_backup) do
    %{summary: "This archive is not a backup of HIAB.", fix: nil}
  end

  # The pre-releases of a version all call themselves that version.
  defp classify({:backup_newer, theirs, ours}) do
    versions = if theirs == ours, do: "", else: " (#{theirs}) than this one (#{ours})"

    %{
      summary: "The backup was made by a newer HIAB#{versions}.",
      fix: "Restore it with the release of HIAB that made it, or a newer one."
    }
  end

  defp classify(:secret_key_base_differs) do
    %{
      summary: "SECRET_KEY_BASE is set, and is not the key this backup's passwords need.",
      fix: "Take it out of .env. The restore then puts the backup's key in the secrets volume."
    }
  end

  defp classify(:backup_key_does_not_fit) do
    %{
      summary: "The key in the backup does not open the passwords in it.",
      fix:
        "HIAB could not start on it, so the database was emptied again. Restore another backup."
    }
  end

  defp classify({:postgres_older, from, to}) do
    %{
      summary: "The backup is from PostgreSQL #{from}, and this server is PostgreSQL #{to}.",
      fix: "Use a server of version #{from} or newer."
    }
  end

  defp classify({:restore_would_fail, {:helper_failed, _status, output}}) do
    %{
      summary: "This database server cannot take the backup. Nothing was changed.",
      fix: last_line(output)
    }
  end

  defp classify({:dump_not_restorable, {:helper_failed, _status, output}}) do
    %{summary: "The database dump in the backup cannot be read.", fix: last_line(output)}
  end

  defp classify({:database_not_restored, {:helper_failed, _status, output}}) do
    %{
      summary:
        "Restoring the database failed. It is empty now, and HIAB does not start on it " <>
          "until a restore has worked.",
      fix: last_line(output)
    }
  end

  defp classify({:database_not_emptied, {:helper_failed, _status, output}}) do
    %{
      summary: "The database could not be emptied for the restore, and nothing was changed.",
      fix: last_line(output)
    }
  end

  defp classify(:restore_running) do
    %{
      summary: "Another restore of HIAB into this database is running.",
      fix: "Wait until it has ended. If it was only just cut off, that takes a minute."
    }
  end

  defp classify({:sessions_left, _pids}) do
    %{
      summary: "An earlier restore was cut off, and the database server does not let go of it.",
      fix: "Restart the database server, then run this again."
    }
  end

  defp classify({:key_not_written, name, _reason}) do
    %{
      summary: "The key #{name} could not be written to HIAB's secrets directory.",
      fix: "Nothing was restored. Check that the volume homelab-iab-secrets can be written to."
    }
  end

  defp classify(:interrupted_by_restore) do
    %{
      summary: "HIAB was restored from a backup made while this was going on.",
      fix: "Run it again."
    }
  end

  # -- restoring (`Homelab.Backups.Restore`) --

  defp classify(:no_mounts_recorded) do
    %{
      summary: "This backup was made before HIAB backed up an app's own volumes and folders.",
      fix: "Take a new backup."
    }
  end

  defp classify(:restore_in_flight) do
    %{summary: "This app is already being restored.", fix: nil}
  end

  defp classify({:restore_mount_missing, path}) do
    %{
      summary: "The backup has #{path}, and the app no longer mounts anything there.",
      fix: "Add the mount back under Volumes, then restore again."
    }
  end

  defp classify({:restore_mount_skipped, path, _reason}) do
    %{
      summary: "The backup has #{path}, which is not on this host's disk any more.",
      fix: nil
    }
  end

  defp classify({:restore_kind_changed, path, from, to}) do
    %{
      summary: "#{path} is a #{kind(from)} in the backup and a #{kind(to)} in the app now.",
      fix: nil
    }
  end

  defp classify({:restore_in_use, names}) do
    %{
      summary: "Something else that writes to the same files is running.",
      fix: "Stop #{Enum.join(names, ", ")}, then restore again."
    }
  end

  defp classify({:restore_files_missed, path, expected, written}) do
    %{
      summary:
        "#{path} has #{expected} files and folders in the backup, and #{written} were " <>
          "written. The app has the files it had before.",
      fix: nil
    }
  end

  defp classify({:restore_not_undone, _reason, _undo_reason}) do
    %{
      summary:
        "The restore failed, and the files it replaced are not back yet. The app stays " <>
          "stopped until they are.",
      fix: "HIAB keeps trying. Check that Docker is running and the disk has space."
    }
  end

  defp classify({:target_unavailable, _}) do
    %{
      summary: "The backup destination could not be reached, so nothing was written.",
      fix: "Check the target's endpoint and credentials under Settings → Backups."
    }
  end

  defp classify({:target_write_failed, _}) do
    %{
      summary: "The destination refused a write part-way through; the archive was discarded.",
      fix: "Check free space and credentials on the target."
    }
  end

  defp classify({:part_failed, number, status, _}) do
    %{
      summary: "Uploading part #{number} failed with status #{status}.",
      fix: "Check the bucket's permissions and that the credentials allow multipart uploads."
    }
  end

  defp classify({:too_many_parts, max}) do
    %{
      summary: "The volume needs more than #{max} parts at the configured frame size.",
      fix: "Raise the frame size for this volume."
    }
  end

  defp classify(:key_mismatch) do
    %{
      summary: "This archive was written under a different recovery key.",
      fix: "Restore the recovery key this archive was made with, or use a newer archive."
    }
  end

  defp classify({:digest_mismatch, _, _}) do
    %{
      summary: "The restored bytes do not match what was backed up; nothing was written.",
      fix: "Treat this archive as unusable and check the storage it came from."
    }
  end

  defp classify({:frame_tampered, index}) do
    %{
      summary: "Chunk #{index} of the archive is corrupt or was altered.",
      fix: "Treat this archive as unusable and check the storage it came from."
    }
  end

  defp classify({:frame_truncated, index}) do
    %{summary: "Chunk #{index} of the archive is incomplete.", fix: storage_fix()}
  end

  defp classify({:frame_out_of_order, expected, got}) do
    %{
      summary: "The archive's chunks are out of order (expected #{expected}, found #{got}).",
      fix: storage_fix()
    }
  end

  defp classify({:frame_count_mismatch, expected, got}) do
    %{
      summary: "The archive is short: #{got} of #{expected} chunks are present.",
      fix: storage_fix()
    }
  end

  defp classify({:read_failed, {:range_failed, status, _body}}) when status in [401, 403] do
    %{
      summary: "The storage refused to give the archive (#{status}).",
      fix: "Check that the access key may read the bucket, then try again."
    }
  end

  defp classify({:read_failed, {:not_found, _key}}) do
    %{summary: "The archive is not at the destination any more.", fix: "Restore another backup."}
  end

  defp classify({:read_failed, _reason}) do
    %{
      summary: "The destination stopped giving the archive part way through.",
      fix: "Check that the destination answers, then try again."
    }
  end

  defp classify({:runner_exited, _reason}) do
    %{summary: "The process running this stopped before it finished.", fix: "Run it again."}
  end

  defp classify(:interrupted_by_restart) do
    %{
      summary: "HIAB restarted while this was running, so it did not finish.",
      fix: "Run it again."
    }
  end

  defp classify({:archive_exception, message}) do
    %{summary: "The backup stopped on an unexpected error.", fix: first_line(message)}
  end

  # `PermanentHome.managed_root/0` and the local target both raise with a full
  # explanation when they are unconfigured, so that text IS the summary.
  defp classify(message) when is_binary(message) do
    %{summary: first_line(message), fix: nil}
  end

  defp classify(%{__struct__: _} = exception) do
    %{summary: first_line(Exception.message(exception)), fix: nil}
  end

  defp classify(_other) do
    %{summary: "It stopped on an error HIAB has no explanation for.", fix: nil}
  end

  defp docker_unreachable do
    %{summary: "HIAB could not reach Docker.", fix: "Check that Docker is running on the host."}
  end

  defp leave_out_fix, do: "Leave it out of backups under Volumes."

  defp kind("dir"), do: "folder"
  defp kind("file"), do: "file"

  defp storage_fix, do: "Treat this archive as unusable and check the storage it came from."

  # A script's last line is the one it stopped on.
  defp last_line(output),
    do: output |> String.split("\n", trim: true) |> List.last() |> first_line()

  defp first_line(nil), do: nil

  defp first_line(text) when is_binary(text) do
    text
    |> String.split("\n", parts: 2)
    |> List.first()
    |> String.trim()
    |> case do
      "" -> nil
      line -> String.slice(line, 0, 300)
    end
  end

  defp first_line(_), do: nil

  defp detail(reason) when is_binary(reason), do: String.slice(reason, 0, 2_000)
  defp detail(reason), do: reason |> inspect(limit: :infinity) |> String.slice(0, 2_000)
end
