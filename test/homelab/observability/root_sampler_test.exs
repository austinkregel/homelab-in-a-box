defmodule Homelab.Observability.RootSamplerTest do
  use ExUnit.Case, async: true

  alias Homelab.Observability.RootSampler

  defp decision(kind) do
    {decision, _attributes, _tracestate} =
      RootSampler.should_sample(%{}, 1, [], "span", kind, %{}, RootSampler.setup(%{}))

    decision
  end

  test "a database query or Docker call on its own starts no trace" do
    assert decision(:client) == :drop
  end

  test "a request, a job and a release step each start one" do
    for kind <- [:server, :consumer, :producer, :internal] do
      assert decision(kind) == :record_and_sample
    end
  end
end
