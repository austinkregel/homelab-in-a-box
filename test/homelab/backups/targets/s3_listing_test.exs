defmodule Homelab.Backups.Targets.S3ListingTest do
  @moduledoc "A bucket with more objects than one listing gives."
  use Homelab.DataCase, async: false

  alias Homelab.Backups.{Instance, StoredManifest}
  alias Homelab.Backups.Targets.S3
  alias Homelab.FakeS3

  @recovery_key String.duplicate("k", 32)

  defp write!(config, key, bytes \\ "x") do
    {:ok, handle} = S3.open(config, key)
    {:ok, handle} = S3.write(handle, bytes)
    {:ok, _stored} = S3.close(handle)
  end

  test "is listed to the end" do
    s3 = FakeS3.start!(page: 3)
    keys = for n <- 11..20, do: "notes/#{n}"
    Enum.each(keys, &write!(s3, &1))

    assert {:ok, listed} = S3.list(s3, "")
    assert Enum.map(listed, & &1.key) == keys
    assert Enum.all?(listed, &(&1.bytes == 1))
  end

  test "does not lose its newest backups of HIAB" do
    s3 = FakeS3.start!(page: 3)

    for day <- 11..19 do
      key = "_homelab/202612#{day}T040000Z-1-0a0b0c0d"
      write!(s3, key)
      :ok = StoredManifest.write(S3, s3, manifest(key), @recovery_key)
    end

    assert {:ok, [newest | _] = stored} = Instance.stored(S3, s3, @recovery_key)
    assert length(stored) == 9
    assert newest["key"] == "_homelab/20261219T040000Z-1-0a0b0c0d"
  end

  test "says so when a listing goes on and does not say where" do
    s3 = FakeS3.start!()
    bypass = Bypass.open()

    Bypass.expect(bypass, fn conn ->
      Plug.Conn.resp(
        conn,
        200,
        "<ListBucketResult><IsTruncated>true</IsTruncated></ListBucketResult>"
      )
    end)

    assert {:error, {:list_failed, 200, _}} =
             S3.list(%{s3 | endpoint: "http://localhost:#{bypass.port}"}, "")
  end

  test "is not mixed with a prefix that starts the same" do
    s3 = FakeS3.start!(prefix: "hiab")
    write!(s3, "notes/1")
    write!(%{s3 | prefix: "hiab-old"}, "notes/2")

    assert {:ok, [%{key: "notes/1"}]} = S3.list(s3, "")
  end

  defp manifest(key) do
    %{
      "id" => "0a0b0c0d",
      "key" => key,
      "version" => 1,
      "compression" => "none",
      "frame_size" => 1024,
      "frames" => 1,
      "plaintext_bytes" => 1,
      "stored_bytes" => 1,
      "plaintext_sha256" => String.duplicate("0", 64),
      "archive_sha256" => String.duplicate("0", 64),
      "wrapped_data_key" => "AAAA",
      "key_fingerprint" => "0011223344556677",
      "created_at" => "2026-12-11T04:00:00Z",
      "hiab_version" => "0.1.0"
    }
  end
end
