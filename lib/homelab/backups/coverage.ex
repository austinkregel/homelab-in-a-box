defmodule Homelab.Backups.Coverage do
  @moduledoc """
  Which of an app's mounts its backups hold, and whether that protects the app.

  Worked out from what is already recorded: the app's settings, what HIAB last saw behind
  each mount (`Homelab.Backups.Mount`), and the manifests of its completed backups. Nothing
  here asks Docker, so a page can show it for every app.
  """

  alias Homelab.Backups.{BackupJob, Contents, Mount}
  alias Homelab.Deployments.{Access, Deployment, SpecBuilder, VolumeSpec}

  @typedoc """
  A mount and its state:

    * `:protected` - a backup that can be restored holds it
    * `:action_needed` - HIAB cannot decide whether to back it up (`question`)
    * `:not_backed_up` - it is left out, for `reason`
    * `:never_succeeded` - the app has been backed up, and no run has worked
    * `:unprotected` - no backup that could be restored after losing this machine holds it
    * `:unchecked` - one held it, and the destination could not be asked whether it is there

  `held?` is whether it would be `:protected` if the recovery key were confirmed: this
  machine can restore it either way.

  `inside` is the path of the app's folder it is mounted in, for a filesystem that is not
  one of the app's own mounts.
  """
  @type mount :: %{
          path: String.t(),
          source: String.t(),
          type: String.t(),
          kind: :dir | :file | :other | nil,
          inside: String.t() | nil,
          state:
            :protected
            | :action_needed
            | :not_backed_up
            | :never_succeeded
            | :unprotected
            | :unchecked,
          held?: boolean(),
          reason: :left_out | :borrowed | :network | :memory | :not_files | nil,
          question: %Mount{} | nil
        }

  @doc """
  The app's mounts, in the order its settings have them, each folder followed by what is
  mounted inside it. `known` are the app's `Mount` rows and `jobs` its backups.

  Without `key_confirmed?` (`Homelab.Backups.Keys.confirmed/0`) no backup protects anything:
  the key that reads them may be nowhere but on this machine.
  """
  @spec mounts(Deployment.t(), [BackupJob.t()], [Mount.t()], boolean()) :: [mount()]
  def mounts(%Deployment{} = deployment, jobs, known, key_confirmed?) do
    configured =
      for volume <- SpecBuilder.volumes(deployment) do
        %{
          path: volume.target,
          type: volume.type,
          source: Mount.source(volume.type, volume.source),
          inside: nil
        }
      end

    borrowed = borrowed_paths(deployment)
    held = held(jobs)
    ended? = Enum.any?(jobs, &(&1.status in [:completed, :failed]))
    worked? = Enum.any?(jobs, &(lost?(&1) or &1.archive_state == :no_manifest))
    unheld = if held == %{} and ended? and not worked?, do: :never_succeeded, else: :unprotected

    configured
    |> Enum.flat_map(&[&1 | nested(&1, configured, known)])
    |> Enum.map(fn mount ->
      row = row(known, mount)
      {state, reason} = state(mount, row, borrowed, held, unheld)

      Map.merge(mount, %{
        kind: row && row.kind,
        state: if(key_confirmed?, do: state, else: without_key(state)),
        held?: state == :protected,
        reason: reason,
        question: if(state == :action_needed, do: row)
      })
    end)
  end

  @doc """
  Whether the app's backups protect it, from `mounts/4`. `:nothing` is an app that keeps
  nothing a backup would hold, `:partial` one with a mount that no backup holds yet, and
  `:unchecked` one whose backups hold everything if they are still at the destination.
  """
  @spec state([mount()]) ::
          :protected
          | :partial
          | :action_needed
          | :never_succeeded
          | :unprotected
          | :unchecked
          | :nothing
  def state(mounts) do
    states = mounts |> Enum.map(& &1.state) |> Enum.reject(&(&1 == :not_backed_up)) |> Enum.uniq()

    cond do
      :action_needed in states -> :action_needed
      states == [] -> :nothing
      states == [:protected] -> :protected
      states -- [:protected, :unchecked] == [] -> :unchecked
      :protected in states or :unchecked in states -> :partial
      true -> hd(states)
    end
  end

  @doc """
  Whether a backup can be put back: it completed, says which mounts it holds, and is not
  `lost?/1`.
  """
  def restorable?(%BackupJob{status: :completed, manifest: %{"mounts" => [_ | _]}} = job),
    do: not lost?(job)

  def restorable?(%BackupJob{}), do: false

  @doc """
  Whether a completed backup is known not to be readable any more: it is gone from the
  destination or damaged there, or needs another recovery key.
  """
  def lost?(%{archive_state: state}), do: state in [:missing, :damaged, :other_key]

  @doc "The paths an app mounts that are another app's to back up."
  def borrowed_paths(%Deployment{} = deployment) do
    deployment
    |> Access.effective_volumes()
    |> Enum.map(&VolumeSpec.normalize/1)
    |> Enum.filter(& &1["borrowed"])
    |> MapSet.new(& &1["container_path"])
  end

  # What the backups hold, each with whether one that holds it is there. One without its
  # manifest beside it is lost with this machine, so it protects nothing.
  defp held(jobs) do
    for %{manifest: %{"mounts" => mounts}} = job <- jobs,
        restorable?(job) and job.archive_state != :no_manifest,
        %{"path" => path, "source" => source} <- mounts,
        reduce: %{} do
      held ->
        state = if job.archive_state == :present, do: :protected, else: :unchecked
        Map.update(held, {path, source}, state, &if(&1 == :protected, do: &1, else: state))
    end
  end

  defp row(known, %{path: path, source: source}),
    do: Enum.find(known, &(&1.container_path == path and &1.source == source))

  # What HIAB saw mounted inside one of the app's folders. It goes with the folder when that
  # is left out, and one under another of the app's own mounts is hidden from the app by it.
  defp nested(%{type: "bind", path: path, source: source} = folder, configured, known) do
    for %Mount{storage: storage} = row when storage in [:disk, :network, :unknown] <-
          Enum.sort_by(known, & &1.container_path),
        not match?(%Mount{left_out: true}, row(known, folder)),
        row.container_path != path,
        Contents.within?(row.container_path, path),
        row.source == Path.join(source, Path.relative_to(row.container_path, path)),
        not Enum.any?(
          configured,
          &(&1.path != path and Contents.within?(&1.path, path) and
              Contents.within?(row.container_path, &1.path))
        ) do
      %{path: row.container_path, type: "bind", source: row.source, inside: path}
    end
  end

  defp nested(_volume, _configured, _known), do: []

  defp without_key(state) when state in [:protected, :unchecked], do: :unprotected
  defp without_key(state), do: state

  defp state(mount, row, borrowed, held, unheld) do
    case reason_left_out(mount, row, borrowed) do
      nil ->
        if row && row.question,
          do: {:action_needed, nil},
          else: {Map.get(held, {mount.path, mount.source}, unheld), nil}

      reason ->
        {:not_backed_up, reason}
    end
  end

  defp reason_left_out(mount, row, borrowed) do
    if MapSet.member?(borrowed, mount.path), do: :borrowed, else: reason_left_out(row)
  end

  defp reason_left_out(nil), do: nil
  defp reason_left_out(%Mount{left_out: true}), do: :left_out
  defp reason_left_out(%Mount{question: question}) when question != nil, do: nil
  defp reason_left_out(%Mount{storage: :network}), do: :network
  defp reason_left_out(%Mount{storage: :memory}), do: :memory
  defp reason_left_out(%Mount{kind: :other}), do: :not_files
  defp reason_left_out(%Mount{}), do: nil
end
