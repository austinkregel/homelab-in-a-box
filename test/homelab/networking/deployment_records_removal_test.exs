defmodule Homelab.Networking.DeploymentRecordsRemovalTest do
  @moduledoc """
  `Networking.cleanup_deployment_dns_records/1`: what stands in the way of removing an app's
  records, and what does not.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.Mocks.DnsProvider
  alias Homelab.Networking
  alias Homelab.Services.ActivityLog

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    zone = insert(:dns_zone, name: "example.com")
    deployment = insert(:deployment, domain: "app.example.com")
    %{zone: zone, deployment: deployment}
  end

  defp record(context, attrs) do
    defaults = [
      dns_zone: context.zone,
      deployment: context.deployment,
      name: "app",
      scope: :internal,
      provider_record_id: "id_1"
    ]

    insert(:dns_record, Keyword.merge(defaults, attrs))
  end

  defp at_provider(attrs \\ %{}),
    do: Map.merge(%{id: "id_1", name: "app.example.com", type: "A", value: "192.168.1.10"}, attrs)

  defp clean_up(context), do: Networking.cleanup_deployment_dns_records(context.deployment.id)
  defp rows(context), do: Networking.list_dns_records_for_deployment(context.deployment.id)

  defp without_provider(key) do
    provider = Application.get_env(:homelab, key)
    Application.put_env(:homelab, key, nil)
    on_exit(fn -> Application.put_env(:homelab, key, provider) end)
  end

  test "a record that never reached the provider asks it nothing", context do
    # No expectation => no request may be made.
    record(context, provider_record_id: nil, last_sync_error: "refused")

    assert clean_up(context) == :ok
    assert rows(context) == []
  end

  test "a record the provider does not have is gone, whichever way it says so", context do
    for reason <- [{:api_error, 404, ""}, {:api_error, 400, ""}, :unknown_record_id] do
      record(context, [])
      expect(DnsProvider, :delete_record, fn _zone, "id_1" -> {:error, reason} end)

      expect(DnsProvider, :list_records, fn _zone ->
        {:ok, [at_provider(%{id: "x", name: "b"})]}
      end)

      assert clean_up(context) == :ok
      assert rows(context) == []
    end
  end

  test "a record that is there under another id is deleted there", context do
    record(context, [])

    DnsProvider
    |> expect(:delete_record, fn _zone, "id_1" -> {:error, {:api_error, 404, ""}} end)
    |> expect(:list_records, fn _zone ->
      {:ok, [at_provider(%{id: "other", value: "192.168.1.99"}), at_provider(%{id: "id_2"})]}
    end)
    |> expect(:delete_record, fn _zone, "id_2" -> :ok end)

    assert clean_up(context) == :ok
    assert rows(context) == []
  end

  test "a 400 for a record that is there under its id is a refusal", context do
    record(context, [])

    DnsProvider
    |> expect(:delete_record, fn _zone, "id_1" -> {:error, {:api_error, 400, "locked"}} end)
    |> expect(:list_records, fn _zone -> {:ok, [at_provider()]} end)

    assert {:error, {:dns_deletion_failed, failures}} = clean_up(context)
    assert failures == [{"app.example.com", "Mock DNS answered 400: locked"}]
    assert [_kept] = rows(context)
  end

  test "a 404 is not taken for gone when the list cannot be read", context do
    record(context, [])

    DnsProvider
    |> expect(:delete_record, fn _zone, "id_1" -> {:error, {:api_error, 404, ""}} end)
    |> expect(:list_records, fn _zone -> {:error, {:api_error, 503, "busy"}} end)

    assert {:error, {:dns_deletion_failed, [{_name, reason}]}} = clean_up(context)
    assert reason == "Mock DNS answered 503: busy (while listing its records)"
    assert [_kept] = rows(context)
  end

  test "any other answer is a refusal, and the list is not asked", context do
    # No list_records expectation => it must not be called.
    record(context, [])

    for {reason, said} <- [
          {{:api_error, 403, %{"message" => "read only"}}, "Mock DNS answered 403: read only"},
          {{:api_error, 401, %{"errors" => [%{"message" => "bad token"}]}},
           "Mock DNS answered 401: bad token"},
          {{:connection_error, %Req.TransportError{reason: :econnrefused}},
           "Mock DNS could not be reached: connection refused"}
        ] do
      expect(DnsProvider, :delete_record, fn _zone, "id_1" -> {:error, reason} end)
      assert {:error, {:dns_deletion_failed, [{"app.example.com", ^said}]}} = clean_up(context)
      assert [%{provider_record_id: "id_1"}] = rows(context)
    end
  end

  test "a provider that is no longer selected cannot refuse, and Activity says what is left",
       context do
    without_provider(:internal_dns_provider)
    record(context, [])

    assert clean_up(context) == :ok
    assert rows(context) == []

    assert [%{level: :warn, message: message, metadata: metadata}] = ActivityLog.recent(1)
    assert message =~ "Forgot the A record app.example.com without deleting it"
    assert message =~ "no DNS provider is set up for the internal scope"
    assert metadata.deployment_id == context.deployment.id
  end

  test "nor can one whose address or key was removed", context do
    record(context, [])
    expect(DnsProvider, :delete_record, fn _zone, "id_1" -> {:error, :not_configured} end)

    assert clean_up(context) == :ok
    assert rows(context) == []
    assert [%{level: :warn, message: message}] = ActivityLog.recent(1)
    assert message =~ "Mock DNS has no address or credentials"
  end

  describe "a refusal after another record was deleted" do
    setup context do
      record(context, scope: :public, provider_record_id: "pub_1")
      record(context, scope: :internal, provider_record_id: "int_1")

      DnsProvider
      |> expect(:delete_record, fn _zone, "pub_1" -> :ok end)
      |> expect(:delete_record, fn _zone, "int_1" -> {:error, {:api_error, 403, "no"}} end)

      :ok
    end

    test "publishes the deleted one again, so the app keeps its names", context do
      DnsProvider
      |> expect(:list_records, fn _zone -> {:ok, []} end)
      |> expect(:create_record, fn _zone, %{name: "app"} -> {:ok, %{id: "pub_2"}} end)

      assert {:error, {:dns_deletion_failed, [{"app.example.com", "Mock DNS answered 403: no"}]}} =
               clean_up(context)

      assert context |> rows() |> Enum.map(& &1.provider_record_id) |> Enum.sort() ==
               ["int_1", "pub_2"]
    end

    test "says so when it cannot be put back", context do
      expect(DnsProvider, :list_records, fn _zone -> {:error, {:api_error, 503, "busy"}} end)

      assert {:error, {:dns_deletion_failed, [{_, "Mock DNS answered 403: no"}, {_, lost}]}} =
               clean_up(context)

      assert lost =~ "deleted, and not put back: Mock DNS answered 503"

      assert [%{provider_record_id: nil, last_sync_error: error}] =
               context |> rows() |> Enum.filter(&(&1.scope == :public))

      assert error =~ "busy"
    end
  end

  describe "a name another app answers on too" do
    test "stays published, and its record goes to that app", context do
      # No expectation => no request may be made.
      other =
        insert(:deployment,
          domain: "docs.example.com",
          additional_domains: [%{"host" => "App.example.com", "path_prefix" => "/docs"}]
        )

      record = record(context, [])

      assert clean_up(context) == :ok

      assert {:ok, %{provider_record_id: "id_1", deployment_id: owner}} =
               Networking.get_dns_record(record.id)

      assert owner == other.id
    end

    test "is deleted with the last app that answers on it", context do
      other = insert(:deployment, domain: "app.example.com")
      record(context, [])
      assert clean_up(context) == :ok
      Repo.delete!(context.deployment)

      expect(DnsProvider, :delete_record, fn _zone, "id_1" -> :ok end)
      assert Networking.cleanup_deployment_dns_records(other.id) == :ok
      assert Networking.list_dns_records_for_deployment(other.id) == []
    end

    test "does not hold back the app's other records", context do
      insert(:deployment, domain: "app.example.com")
      record(context, [])
      record(context, name: "@", provider_record_id: "id_2")

      expect(DnsProvider, :delete_record, fn _zone, "id_2" -> :ok end)
      assert clean_up(context) == :ok
    end
  end
end
