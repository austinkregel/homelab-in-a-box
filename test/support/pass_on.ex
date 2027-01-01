defmodule Homelab.Test.PassOn do
  @moduledoc """
  Passes a request that a fake provider got for `localhost` on to the server the test has
  there, such as a `Bypass`, and answers with what that says.
  """

  @doc "For a plug of `Req`."
  @spec answer(Plug.Conn.t()) :: Plug.Conn.t()
  def answer(%Plug.Conn{host: "localhost"} = conn) do
    response =
      Req.request!(
        method: conn.method,
        url: "http://localhost:#{conn.port}#{conn.request_path}",
        params: URI.decode_query(conn.query_string),
        headers: conn.req_headers,
        body: Req.Test.raw_body(conn),
        retry: false,
        redirect: false,
        raw: true
      )

    conn = Enum.reduce(response.headers, conn, &put_header/2)
    Plug.Conn.send_resp(conn, response.status, response.body)
  end

  defp put_header({name, values}, conn),
    do: Plug.Conn.put_resp_header(conn, name, Enum.join(values, ", "))
end
