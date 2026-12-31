defmodule Homelab.DnsProviders.Unifi.Client do
  @moduledoc """
  Requests to a UniFi console, for both of its DNS APIs: the API key header, the timeouts
  every DNS driver uses, and a self-signed certificate when the operator allows one.
  """

  alias Homelab.DnsProviders.Request

  @type config :: %{
          host: String.t(),
          api_key: String.t(),
          site: String.t(),
          skip_tls_verify: boolean()
        }
  @type error ::
          {:error, {:api_error, pos_integer(), term()} | {:connection_error, Exception.t()}}

  @doc """
  The body of an answer whose status is in `expected`. Any other status is an error with that
  status and the body.
  """
  @spec request(config(), atom(), String.t(), [pos_integer()], keyword()) ::
          {:ok, term()} | error()
  def request(config, method, path, expected, opts \\ []) do
    [method: method, url: config.host <> path, headers: [{"x-api-key", config.api_key}]]
    |> Keyword.merge(Request.options(connect_options(config)))
    |> Keyword.merge(opts)
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: status, body: body}} ->
        if status in expected, do: {:ok, body}, else: {:error, {:api_error, status, body}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  defp connect_options(%{skip_tls_verify: true}), do: [transport_opts: [verify: :verify_none]]
  defp connect_options(_config), do: []
end
