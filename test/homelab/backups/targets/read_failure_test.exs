defmodule Homelab.Backups.Targets.ReadFailureTest do
  @moduledoc """
  A destination that has an archive and does not give it, which says nothing about whether
  the archive is whole.
  """
  use Homelab.DataCase, async: false

  alias Homelab.Backups.{Archive, Failure}
  alias Homelab.Backups.Targets.{LocalDisk, S3}
  alias Homelab.BackupTarget
  alias Homelab.FakeS3

  @key "notes/20261201T040000Z-1-0a0b0c0d"
  @master_key String.duplicate("k", 32)

  setup do
    target = BackupTarget.configure_local(daemon: false)
    %{config: %{root: target.backup_root}}
  end

  defp write!(target, config) do
    source = fn acc, fun -> with {:cont, acc} <- fun.("some files", acc), do: {:ok, acc} end
    {:ok, manifest} = Archive.create(source, target, config, @key, master_key: @master_key)
    manifest
  end

  defp read(manifest, target, config) do
    assert {:error, reason} = Archive.verify(manifest, target, config, master_key: @master_key)
    {reason, Failure.describe(reason)}
  end

  test "S3 that refuses it" do
    s3 = FakeS3.start!()
    manifest = write!(S3, s3)
    FakeS3.refuse(s3, fn method, _key -> method == "GET" end)

    assert {{:read_failed, {:range_failed, 403, _}}, said} = read(manifest, S3, s3)
    assert said.summary == "The storage refused to give the archive (403)."
    assert said.fix =~ "access key"
  end

  test "S3 where it is gone" do
    s3 = FakeS3.start!()
    manifest = write!(S3, s3)
    :ok = S3.delete(s3, @key)

    assert {{:read_failed, {:not_found, @key}}, said} = read(manifest, S3, s3)
    assert said.summary == "The archive is not at the destination any more."
  end

  test "S3 that does not answer" do
    bypass = Bypass.open()
    s3 = FakeS3.start!(bypass: bypass)
    manifest = write!(S3, s3)
    Bypass.down(bypass)

    assert {{:read_failed, %{reason: :econnrefused}}, said} = read(manifest, S3, s3)
    assert said.summary == "The destination stopped giving the archive part way through."
  end

  test "a disk that cannot read it", ctx do
    manifest = write!(LocalDisk, ctx.config)
    frame = Path.join([ctx.config.root, @key, "frames", "00000000"])
    File.rm!(frame)
    File.mkdir!(frame)

    assert {{:read_failed, :eisdir}, said} = read(manifest, LocalDisk, ctx.config)
    assert said.summary == "The destination stopped giving the archive part way through."
  end
end
