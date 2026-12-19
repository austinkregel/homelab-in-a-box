defmodule Homelab.Docker.NetworkRaceDaemonTest do
  @moduledoc """
  Several apps deployed into a new space at once each ensure the space's network, against
  a real daemon (`:integration`; see `Homelab.SwarmTestDaemon`).
  """

  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag :capture_log

  alias Homelab.Docker.Client
  alias Homelab.Docker.Network
  alias Homelab.SwarmTestDaemon

  @net "homelab_tenant_racetest"

  setup do
    # Each app is ensured from a process of its own.
    SwarmTestDaemon.use!(global: true)
    url = System.fetch_env!("HOMELAB_TEST_DOCKER_URL")

    on_exit(fn ->
      {:ok, %Req.Response{status: status}} = Req.delete("#{url}/networks/#{@net}", retry: false)
      assert status in [204, 404]
    end)
  end

  test "everyone who ensures a new network at the same time gets it, and there is one" do
    results =
      1..10
      |> Task.async_stream(fn _ -> Network.ensure_for_workload(@net) end,
        max_concurrency: 10,
        timeout: 60_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.uniq(results) == [:ok]

    filters = URI.encode_www_form(Jason.encode!(%{name: [@net]}))
    assert {:ok, [%{"Name" => @net}]} = Client.get("/networks?filters=#{filters}")
  end
end
