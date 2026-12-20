defmodule Homelab.Observability.StackHttp do
  @moduledoc """
  Requests to the observability stack's apps, at the port their role listens on. The apps
  publish no ports, so HIAB has to be on their network.

  Anything but an answer in the 200s is `{:error, reason}`, with the reason a sentence that
  names the app.
  """

  alias Homelab.Observability.StackRoles

  @type answer :: {:ok, binary()} | {:error, String.t()}

  @spec get(String.t(), atom(), String.t(), keyword()) :: answer()
  def get(host, role, path, params \\ []),
    do: request(host, role, path, method: :get, params: params)

  @doc "Posts `body`, of the content type `type`."
  @spec post(String.t(), atom(), String.t(), binary(), String.t()) :: answer()
  def post(host, role, path, body, type) do
    options = [method: :post, body: body]
    request(host, role, path, options, [{"content-type", type}])
  end

  # Each request has a connection of its own. One kept open dies unnoticed when HIAB leaves
  # the network, and the next request over it would fail although the app is there.
  defp request(host, role, path, options, headers \\ []) do
    [
      url: "http://#{host}:#{StackRoles.port(role)}#{path}",
      headers: [{"connection", "close"} | headers],
      decode_body: false,
      retry: false,
      connect_options: [timeout: 2_000],
      receive_timeout: 5_000
    ]
    |> Keyword.merge(options)
    |> Keyword.merge(Application.get_env(:homelab, __MODULE__, []))
    |> Req.request()
    |> answer(StackRoles.template(role).name)
  end

  defp answer({:ok, %{status: status, body: body}}, _name) when status in 200..299,
    do: {:ok, body}

  defp answer({:ok, %{status: status}}, name), do: {:error, "#{name} answered #{status}"}

  defp answer({:error, reason}, name),
    do: {:error, "#{name} does not answer: #{Exception.message(reason)}"}
end
