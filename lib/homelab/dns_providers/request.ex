defmodule Homelab.DnsProviders.Request do
  @moduledoc """
  The `Req` options every DNS driver sends its requests with.

  Someone waits for these requests: the operator who removes an app or saves a record. A
  provider that is switched off gets 5 seconds to accept a connection and one more try,
  instead of Req's 30 seconds and three.
  """

  @doc "The options, with `connect_options` added to the ones for the connection."
  @spec options(keyword()) :: keyword()
  def options(connect_options \\ []) do
    [
      connect_options: [timeout: 5_000] ++ connect_options,
      receive_timeout: 15_000,
      max_retries: 1
    ]
  end
end
