defmodule Homelab.Backups.Mount do
  @moduledoc """
  One of an app's mounts as its backups know it: what was behind it when HIAB last looked
  (`Homelab.Backups.Contents`), and what the operator has said about it.

  What was behind it is kept to tell whether a folder is still where it was. A folder on a
  network share, or on a disk of its own, reads as an ordinary empty folder while that is
  not mounted, and only having seen it there before tells the two apart.

  A row is about the mount at `container_path` while `source` is what is mounted there. The
  same path on another source is another mount, and nothing here applies to it.

    * `left_out` - the operator leaves this mount out of backups.
    * `question` - why HIAB cannot decide whether to back it up, until it is answered or
      stops being true. `found` is the filesystem that raised it.
        * `:unknown_filesystem` - it could be this host's disk or a network share.
        * `:changed` - it is on this host's disk, and was somewhere else before.
        * `:gone` - something was mounted there, inside one of the app's folders, and is
          not now.
  """

  use Ecto.Schema

  schema "backup_mounts" do
    field :container_path, :string
    field :source, :string
    field :kind, Ecto.Enum, values: [:dir, :file, :other]
    field :storage, Ecto.Enum, values: [:disk, :network, :memory, :unknown]
    field :filesystem, :string
    field :left_out, :boolean, default: false
    field :question, Ecto.Enum, values: [:unknown_filesystem, :changed, :gone]
    field :found, :string

    belongs_to :deployment, Homelab.Deployments.Deployment

    timestamps()
  end

  @doc """
  A mount's source in the one form it is compared in. The daemon reports a folder's path
  without the trailing or doubled slashes the operator may have typed.
  """
  def source("bind", "/" <> _ = path), do: Path.expand(path)
  def source(_type, source), do: source

  @doc "The question as the reason a backup fails with (`Homelab.Backups.Failure`)."
  def failure(%{question: :unknown_filesystem} = mount),
    do: {:unknown_filesystem, mount.container_path, mount.source, mount.found}

  def failure(%{question: question, storage: :network} = mount)
      when question in [:changed, :gone],
      do: {:share_not_mounted, mount.container_path, mount.source}

  def failure(%{question: :changed} = mount),
    do: {:filesystem_changed, mount.container_path, mount.source, mount.filesystem, mount.found}

  def failure(%{question: :gone} = mount),
    do: {:nothing_mounted, mount.container_path, mount.source}
end
