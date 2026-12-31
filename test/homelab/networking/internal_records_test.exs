defmodule Homelab.Networking.InternalRecordsTest do
  @moduledoc """
  `Networking.ensure_internal_records/3` and `remove_internal_records/1`, against a provider
  that keeps the records it is given.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.Mocks.DnsProvider
  alias Homelab.Networking
  alias Homelab.Networking.DnsRecord

  setup :set_mox_global
  setup :verify_on_exit!

  @owner "mail_domain:7"

  setup do
    {:ok, records} = start_supervised({Agent, fn -> %{} end})
    {:ok, calls} = start_supervised({Agent, fn -> [] end}, id: :calls)
    provider = %{records: records, calls: calls}

    DnsProvider
    |> stub(:list_records, fn zone ->
      note(provider, {:list, zone.name})
      {:ok, provider_records(provider)}
    end)
    |> stub(:create_record, fn zone, attrs ->
      id = "id_#{System.unique_integer([:positive])}"
      note(provider, {:create, attrs})
      {:ok, put(provider, id, zone, attrs)}
    end)
    |> stub(:update_record, fn zone, id, attrs ->
      note(provider, {:update, id})
      {:ok, put(provider, id, zone, attrs)}
    end)
    |> stub(:delete_record, fn _zone, id ->
      note(provider, {:delete, id})
      Agent.update(records, &Map.delete(&1, id))
    end)

    insert(:dns_zone, name: "example.com", provider_zone_id: "cf_1")
    %{provider: provider}
  end

  defp put(provider, id, zone, attrs) do
    name = if attrs.name == "@", do: zone.name, else: "#{attrs.name}.#{zone.name}"
    record = Map.merge(attrs, %{id: id, name: name})
    Agent.update(provider.records, &Map.put(&1, id, record))
    record
  end

  defp note(provider, call), do: Agent.update(provider.calls, &[call | &1])
  defp provider_records(provider), do: Agent.get(provider.records, &Map.values/1)

  defp calls(provider, kind) do
    calls = Agent.get(provider.calls, &Enum.reverse/1)
    for call <- calls, elem(call, 0) == kind, do: call
  end

  defp forget_calls(provider), do: Agent.update(provider.calls, fn _ -> [] end)

  defp mx(attrs \\ %{}),
    do: Map.merge(%{type: "MX", name: "@", value: "mail.example.com", priority: 10}, attrs)

  defp srv(service, port),
    do: %{
      type: "SRV",
      name: "_#{service}._tcp",
      value: "mail.example.com",
      priority: 0,
      weight: 1,
      port: port
    }

  # Two MX records at one name, and two SRV records at another.
  defp specs do
    [
      mx(),
      mx(%{value: "backup.example.com", priority: 20}),
      srv("submission", 587),
      srv("submissions", 465),
      srv("imaps", 993),
      srv("imaps", 1993),
      srv("caldavs", 443)
    ]
  end

  defp ensure(specs, domain \\ "example.com"),
    do: Networking.ensure_internal_records(@owner, domain, specs)

  defp rows, do: Repo.all(from r in DnsRecord, order_by: r.id)

  test "writes one record per spec, several at one name included", %{provider: provider} do
    assert {:ok, records} = ensure(specs())

    assert length(records) == 7
    assert length(calls(provider, :create)) == 7
    assert records |> Enum.map(& &1.provider_record_id) |> Enum.uniq() |> length() == 7

    assert Enum.all?(records, &(&1.owner == @owner and &1.managed and &1.scope == :internal))

    assert %{priority: 0, weight: 1, port: 993, value: "mail.example.com", type: "SRV"} =
             Enum.find(provider_records(provider), &(&1.port == 993))

    assert [10, 20] =
             for(
               %{type: "MX", name: "example.com", priority: p} <- provider_records(provider),
               do: p
             )
             |> Enum.sort()
  end

  test "a second call creates and deletes nothing", %{provider: provider} do
    {:ok, first} = ensure(specs())
    forget_calls(provider)

    assert {:ok, second} = ensure(specs())

    assert Enum.map(first, & &1.id) == Enum.map(second, & &1.id)
    assert calls(provider, :create) == []
    assert calls(provider, :delete) == []
  end

  test "a record somebody deleted at the provider comes back", %{provider: provider} do
    {:ok, [%{provider_record_id: id}]} = ensure([mx()])
    Agent.update(provider.records, &Map.delete(&1, id))

    expect(DnsProvider, :update_record, fn _zone, ^id, _attrs ->
      {:error, {:api_error, 404, ""}}
    end)

    assert {:ok, [%{provider_record_id: new_id}]} = ensure([mx()])
    assert new_id != id
    assert [%{id: ^new_id}] = provider_records(provider)
  end

  test "deletes exactly the record that is no longer listed", %{provider: provider} do
    {:ok, records} = ensure(specs())
    dropped = Enum.find(records, &(&1.port == 465))
    forget_calls(provider)

    assert {:ok, left} = ensure(Enum.reject(specs(), &(&1[:port] == 465)))

    assert length(left) == 6
    assert calls(provider, :delete) == [{:delete, dropped.provider_record_id}]
    assert calls(provider, :create) == []
  end

  test "another priority is another record", %{provider: provider} do
    {:ok, [old]} = ensure([mx()])
    assert {:ok, [new]} = ensure([mx(%{priority: 5})])

    assert old.id != new.id
    assert calls(provider, :delete) == [{:delete, old.provider_record_id}]
    assert [%{priority: 5}] = provider_records(provider)
  end

  test "another TTL is the same record", %{provider: provider} do
    {:ok, [old]} = ensure([mx()])
    assert {:ok, [new]} = ensure([mx(%{ttl: 60})])

    assert old.id == new.id
    assert new.ttl == 60
    assert [%{ttl: 60}] = provider_records(provider)
  end

  test "a refused record is returned, and every other one keeps its row and id", context do
    stub(DnsProvider, :create_record, fn zone, attrs ->
      if attrs.port == 993,
        do: {:error, {:api_error, 400, %{"message" => "no such service"}}},
        else: {:ok, put(context.provider, "id_#{attrs.port}_#{attrs.priority}", zone, attrs)}
    end)

    assert {:error, {:internal_dns_records_failed, [{spec, reason}]}} = ensure(specs())
    assert spec == srv("imaps", 993)
    assert reason == "Mock DNS answered 400: no such service"

    {[refused], published} = Enum.split_with(rows(), &(&1.port == 993))
    assert refused.last_sync_error == reason
    assert refused.provider_record_id == nil
    assert length(published) == 6
    assert Enum.all?(published, & &1.provider_record_id)

    # What was written can still be taken back.
    assert Networking.remove_internal_records(@owner) == :ok
    assert rows() == []
    assert provider_records(context.provider) == []
  end

  test "a refused deletion is returned with its record", _context do
    {:ok, [old]} = ensure([mx()])
    stub(DnsProvider, :delete_record, fn _zone, _id -> {:error, {:api_error, 403, "no"}} end)

    assert {:error, {:internal_dns_records_failed, [{%DnsRecord{id: id}, reason}]}} = ensure([])
    assert id == old.id
    assert reason == "Mock DNS answered 403: no"
    assert [_kept] = rows()
  end

  describe "writes nothing" do
    setup %{provider: provider} do
      %{nothing_written: fn -> rows() == [] and Agent.get(provider.calls, & &1) == [] end}
    end

    test "without an internal provider", %{nothing_written: nothing_written?} do
      Application.put_env(:homelab, :internal_dns_provider, nil)
      on_exit(fn -> Application.put_env(:homelab, :internal_dns_provider, DnsProvider) end)

      assert ensure(specs()) == {:error, :no_internal_dns_provider}
      assert nothing_written?.()
    end

    test "when the provider can't hold a type", %{nothing_written: nothing_written?} do
      stub(DnsProvider, :supported_types, fn -> ~w(A CNAME SRV) end)

      assert ensure(specs()) == {:error, {:unsupported_record_types, "mock", ["MX"]}}
      assert nothing_written?.()
    end

    test "when no zone fits, and makes none up", %{nothing_written: nothing_written?} do
      assert ensure(specs(), "example.co.uk") == {:error, {:no_dns_zone_for, "example.co.uk"}}
      assert ensure(specs(), "notexample.com") == {:error, {:no_dns_zone_for, "notexample.com"}}
      assert nothing_written?.()
      assert [_only] = Networking.list_dns_zones()
    end

    test "when a spec is invalid", %{nothing_written: nothing_written?} do
      bad = Map.delete(srv("imaps", 993), :port)

      assert {:error, {:internal_dns_records_failed, [{^bad, changeset}]}} = ensure([mx(), bad])
      assert %{port: ["can't be blank"]} = errors_on(changeset)
      assert nothing_written?.()
    end
  end

  describe "the zone" do
    test "is the longest one the domain is in" do
      insert(:dns_zone, name: "lab.example.com")

      assert {:ok, records} = ensure([mx(), srv("imaps", 993)], "Mail.Lab.example.com")

      assert Enum.map(records, &{&1.name, &1.dns_zone.name}) == [
               {"mail", "lab.example.com"},
               {"_imaps._tcp.mail", "lab.example.com"}
             ]
    end

    test "can be above the domain" do
      assert {:ok, records} = ensure([mx(), srv("imaps", 993)], "mail.lab.example.com")
      assert Enum.map(records, & &1.name) == ["mail.lab", "_imaps._tcp.mail.lab"]
    end

    test "is passed to the driver by row, with its own name", %{provider: provider} do
      {:ok, _} = ensure([mx()])
      assert [{:list, "example.com"}] = calls(provider, :list)
    end

    test "that is added later does not replace the records", %{provider: provider} do
      {:ok, [old]} = ensure([mx()], "lab.example.com")
      insert(:dns_zone, name: "lab.example.com")
      forget_calls(provider)

      assert {:ok, [same]} = ensure([mx()], "lab.example.com")
      assert same.id == old.id
      assert calls(provider, :create) ++ calls(provider, :delete) == []
    end
  end

  describe "remove_internal_records/1" do
    test "deletes the owner's records and no one else's", %{provider: provider} do
      {:ok, _} = ensure(specs())
      insert(:dns_zone, name: "example.org")

      {:ok, [other]} =
        Networking.ensure_internal_records("mail_domain:8", "example.org", [mx()])

      assert Networking.remove_internal_records(@owner) == :ok
      assert Enum.map(rows(), & &1.id) == [other.id]
      assert [%{name: "example.org"}] = provider_records(provider)
    end

    test "keeps a record the provider refuses to delete, and deletes the rest", context do
      {:ok, records} = ensure(specs())
      kept = Enum.find(records, &(&1.port == 993))

      stub(DnsProvider, :delete_record, fn _zone, id ->
        if id == kept.provider_record_id,
          do: {:error, {:api_error, 403, "no"}},
          else: Agent.update(context.provider.records, &Map.delete(&1, id))
      end)

      assert Networking.remove_internal_records(@owner) ==
               {:error,
                {:dns_deletion_failed, [{"_imaps._tcp.example.com", "Mock DNS answered 403: no"}]}}

      assert Enum.map(rows(), & &1.id) == [kept.id]
    end
  end

  describe "one call per owner at a time" do
    # The sandbox gives every process of a test one connection, and a session can take its own
    # lock twice, so the other caller is a connection outside it.
    setup do
      config = Keyword.take(Repo.config(), [:hostname, :port, :username, :password, :database])
      {:ok, other} = start_supervised({Postgrex, config})
      %{other: other}
    end

    test "a second one is refused at once", %{other: other, provider: provider} do
      take = "SELECT pg_advisory_lock(hashtextextended($1, 0))"
      Postgrex.query!(other, take, ["dns_owner:" <> @owner])

      assert ensure(specs()) == {:error, {:internal_records_busy, @owner}}

      assert Networking.remove_internal_records(@owner) ==
               {:error, {:internal_records_busy, @owner}}

      assert Agent.get(provider.calls, & &1) == []
      assert {:ok, _} = Networking.ensure_internal_records("mail_domain:8", "example.com", [mx()])
    end

    test "the lock is let go afterwards, also when the call crashes", %{other: other} do
      free? = fn ->
        %{rows: [[free?]]} =
          Postgrex.query!(other, "SELECT pg_try_advisory_lock(hashtextextended($1, 0))", [
            "dns_owner:" <> @owner
          ])

        Postgrex.query!(other, "SELECT pg_advisory_unlock_all()", [])
        free?
      end

      {:ok, _} = ensure([mx()])
      assert free?.()

      stub(DnsProvider, :update_record, fn _zone, _id, _attrs -> raise "boom" end)
      assert_raise RuntimeError, "boom", fn -> ensure([mx()]) end
      assert free?.()
    end
  end

  test "inside a transaction it raises before anything is written", %{provider: provider} do
    assert_raise ArgumentError, ~r/inside a transaction/, fn ->
      Repo.transaction(fn -> ensure(specs()) end)
    end

    assert Agent.get(provider.calls, & &1) == []
  end
end
