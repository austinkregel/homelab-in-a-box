defmodule Homelab.Backups.ConditionTest do
  @moduledoc "What reading a manifest costs when there are many backups."
  use ExUnit.Case, async: true

  alias Homelab.Backups.{BackupJob, Condition, Keys, StoredManifest}

  @key :crypto.hash(:sha256, "a recovery key")

  defmodule Target do
    @moduledoc "Gives no manifest, and says who asked for it and how much memory they have."
    def kind, do: "s3"

    def read_stream(%{test: test}, key, _opts) do
      :erlang.garbage_collect()
      {:memory, bytes} = Process.info(self(), :memory)
      send(test, {:read, key, bytes})
      {:error, :nothing_there}
    end
  end

  defp backup(app, n) do
    fingerprint = @key |> Keys.backup_master_key() |> Keys.fingerprint_of()

    %{
      schema: BackupJob,
      id: app * 100_000 + n,
      deployment_id: app,
      key: "app#{app}/#{n}",
      kind: "s3",
      place: nil,
      completed_at: DateTime.add(~U[2026-01-01 04:00:00Z], n, :day),
      manifest: %{"stored_bytes" => 10, "key_fingerprint" => fingerprint}
    }
  end

  defp look(per_app) do
    backups = for app <- 1..3, n <- 1..per_app, do: backup(app, n)

    archives =
      for %{key: key, manifest: manifest} <- backups,
          do: %{key: key, bytes: 10, manifest_bytes: StoredManifest.size(manifest)}

    config = %{test: self(), endpoint: "https://s3.example.com", bucket: "b", prefix: ""}
    states = Condition.states(backups, Target, config, archives, @key)

    memory = for app <- 1..3, do: assert_receive({:read, "app" <> _, _}) |> elem(2) |> max(app)
    refute_received {:read, _key, _bytes}
    {Enum.frequencies(Map.values(states)), Enum.max(memory)}
  end

  test "only the newest of each app is read, each by a process that has no more than it" do
    {states, few} = look(10)
    assert states == %{present: 27, unchecked: 3}

    {states, many} = look(3000)
    assert states == %{present: 8997, unchecked: 3}
    assert many < few * 2
  end
end
