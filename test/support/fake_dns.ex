defmodule Homelab.FakeDns do
  @moduledoc """
  A DNS provider that keeps the records it is given, behind `Homelab.Mocks.DnsProvider`.
  Needs Mox in global mode when code under test runs in another process.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 2]
  import Mox, only: [stub: 3]

  alias Homelab.Mocks.DnsProvider

  @doc "Starts it with `records`, maps of a full `:name`, a `:type` and a `:value`."
  def start(records \\ []) do
    dns = start_supervised!({Agent, fn -> %{} end}, id: __MODULE__)
    for record <- records, do: add(dns, record)

    stub(DnsProvider, :list_records, fn _zone -> {:ok, records(dns)} end)

    answer(dns)
    stub(DnsProvider, :update_record, fn zone, id, attrs -> {:ok, put(dns, id, zone, attrs)} end)
    stub(DnsProvider, :delete_record, fn _zone, id -> Agent.update(dns, &Map.delete(&1, id)) end)
    dns
  end

  @doc "Has it write the records it is asked for and not say so."
  def lose_answers(dns) do
    stub(DnsProvider, :create_record, fn zone, attrs ->
      _written = create(dns, zone, attrs)
      {:error, {:connection_error, %Req.TransportError{reason: :timeout}}}
    end)
  end

  @doc "Has it answer again after `lose_answers/1`."
  def answer(dns),
    do: stub(DnsProvider, :create_record, fn zone, attrs -> {:ok, create(dns, zone, attrs)} end)

  defp create(dns, zone, attrs),
    do: put(dns, "id_#{System.unique_integer([:positive])}", zone, attrs)

  @doc "Adds a record, as somebody would at the provider."
  def add(dns, record) do
    id = "held_#{System.unique_integer([:positive])}"
    record = Map.merge(%{id: id, priority: nil, weight: nil, port: nil}, record)
    Agent.update(dns, &Map.put(&1, id, record))
  end

  @doc "Every record it holds."
  def records(dns), do: Agent.get(dns, &Map.values/1)

  @doc "The records it holds as `{type, name, value, port}`, sorted."
  def listing(dns, types),
    do: Enum.sort(for r <- records(dns), r.type in types, do: {r.type, r.name, r.value, r.port})

  @doc "Has it answer every deletion with `reason`."
  def refuse_deletions(reason),
    do: stub(DnsProvider, :delete_record, fn _zone, _id -> {:error, reason} end)

  @doc "Takes a record away, as somebody would at the provider."
  def drop(dns, type, name) do
    Agent.update(dns, fn held ->
      Map.reject(held, fn {_id, r} -> {r.type, r.name} == {type, name} end)
    end)
  end

  defp put(dns, id, zone, attrs) do
    name = if attrs.name == "@", do: zone.name, else: "#{attrs.name}.#{zone.name}"
    record = Map.merge(attrs, %{id: id, name: name})
    Agent.update(dns, &Map.put(&1, id, record))
    record
  end
end
