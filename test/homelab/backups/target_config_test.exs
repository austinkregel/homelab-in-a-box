defmodule Homelab.Backups.TargetConfigTest do
  use ExUnit.Case, async: true

  alias Homelab.Backups.{Failure, TargetConfig}
  alias Homelab.Backups.Targets.S3

  defp resolve(endpoint) do
    keys = TargetConfig.settings_keys()

    values = %{
      keys.kind => "s3",
      keys.s3.endpoint => endpoint,
      keys.s3.bucket => "backups",
      keys.s3.access_key_id => "AKIAEXAMPLE",
      keys.s3.secret_access_key => "secret"
    }

    TargetConfig.resolve(&values[&1])
  end

  test "an S3 endpoint is a web address" do
    for endpoint <- ["https://s3.example.com", "http://127.0.0.1:9000", "https://example.com/s3"],
        do: assert({:ok, S3, %{endpoint: ^endpoint}} = resolve(endpoint))

    for endpoint <- ["s3.example.com", "localhost:9000", "ftp://example.com", "https://", "a b"] do
      assert {:error, {:endpoint_not_an_address, ^endpoint} = reason} = resolve(endpoint)
      assert Failure.describe(reason).summary =~ "does not start with https:// or http://"
    end
  end
end
