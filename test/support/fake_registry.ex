defmodule Homelab.FakeRegistry do
  @moduledoc """
  An OCI Distribution registry served by Bypass, for tests of anything that talks to
  registries through `Homelab.Registries.Distribution`.

  It behaves the way the real ones were observed to: `/v2/` answers 401 with a
  `WWW-Authenticate` challenge naming its token service, every other endpoint refuses
  a request without the issued token, `tags/list` pages through `Link` headers, and a
  manifest HEAD carries `Docker-Content-Digest`.

  Every request is reported to the test process as
  `{:registry_request, method, path, query_params, authorization}`, so a test can
  assert on what was asked rather than only on what came back.

  Routing is done by hand rather than with `Bypass.expect/4` paths: Plug's matcher
  reads any `:`-containing segment -- every `sha256:` digest -- as a wildcard.

      registry =
        FakeRegistry.start(%{
          "team/app" => %{
            tags: ["1.0.0", "1.1.0"],
            manifests: %{"1.1.0" => %{digest: "sha256:aa", body: %{"config" => ...}}},
            blobs: %{"sha256:cfg" => %{...}}
          }
        })

      Distribution.connect("\#{registry.host}/team/app:1.1.0")
  """

  @token "fake-registry-token"

  @type t :: %{bypass: Bypass.t(), host: String.t(), base_url: String.t()}

  @doc """
  Starts a registry serving `repos`.

  Options:
    * `:auth` -- `:bearer` (default), `:basic`, or `:none`
    * `:page_size` -- tags per page the server returns, regardless of `n` (default 2,
      so any test listing more than two tags exercises paging)
    * `:token_status` -- status the token service answers with (default 200)
  """
  @spec start(map(), keyword()) :: t()
  def start(repos, opts \\ []) do
    bypass = Bypass.open()
    test_pid = self()
    host = "localhost:#{bypass.port}"
    base_url = "http://" <> host

    config = %{
      repos: repos,
      auth: Keyword.get(opts, :auth, :bearer),
      page_size: Keyword.get(opts, :page_size, 2),
      token_status: Keyword.get(opts, :token_status, 200),
      base_url: base_url
    }

    Bypass.stub(bypass, :any, :any, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      authorization = conn |> Plug.Conn.get_req_header("authorization") |> List.first()

      send(
        test_pid,
        {:registry_request, conn.method, conn.request_path, conn.query_params, authorization}
      )

      route(conn, config, authorization)
    end)

    %{bypass: bypass, host: host, base_url: base_url}
  end

  @doc "The bearer token this registry issues."
  def token, do: @token

  defp route(%{request_path: "/v2/"} = conn, %{auth: :none}, _authorization),
    do: json(conn, 200, %{})

  defp route(%{request_path: "/v2/"} = conn, %{auth: :bearer} = config, _authorization) do
    conn
    |> Plug.Conn.put_resp_header(
      "www-authenticate",
      ~s(Bearer realm="#{config.base_url}/token",service="fake-registry")
    )
    |> json(401, %{"errors" => [%{"code" => "UNAUTHORIZED"}]})
  end

  defp route(%{request_path: "/v2/"} = conn, %{auth: :basic}, _authorization) do
    conn
    |> Plug.Conn.put_resp_header("www-authenticate", ~s(Basic realm="fake-registry"))
    |> json(401, %{"errors" => [%{"code" => "UNAUTHORIZED"}]})
  end

  defp route(%{request_path: "/token"} = conn, %{token_status: 200}, _authorization),
    do: json(conn, 200, %{"token" => @token})

  defp route(%{request_path: "/token"} = conn, %{token_status: status}, _authorization),
    do: json(conn, status, %{"errors" => [%{"code" => "DENIED"}]})

  defp route(conn, %{auth: :none} = config, _authorization), do: serve_repo(conn, config)

  defp route(conn, %{auth: :bearer} = config, "Bearer " <> @token),
    do: serve_repo(conn, config)

  defp route(conn, %{auth: :basic} = config, "Basic " <> _credentials),
    do: serve_repo(conn, config)

  defp route(conn, _config, _authorization),
    do: json(conn, 401, %{"errors" => [%{"code" => "UNAUTHORIZED"}]})

  defp serve_repo(conn, config) do
    case Regex.run(~r{^/v2/(.+)/(tags/list|manifests/[^/]+|blobs/[^/]+)$}, conn.request_path) do
      [_, repo, "tags/list"] -> with_repo(conn, config, repo, &tags_page(&1, &2, config))
      [_, repo, "manifests/" <> ref] -> with_repo(conn, config, repo, &manifest(&1, &2, ref))
      [_, repo, "blobs/" <> digest] -> with_repo(conn, config, repo, &blob(&1, &2, digest))
      nil -> json(conn, 404, %{"errors" => [%{"code" => "NOT_FOUND"}]})
    end
  end

  defp with_repo(conn, config, repo, fun) do
    case Map.fetch(config.repos, repo) do
      {:ok, data} -> fun.(conn, data)
      :error -> json(conn, 404, %{"errors" => [%{"code" => "NAME_UNKNOWN"}]})
    end
  end

  defp tags_page(conn, data, config) do
    tags = Map.get(data, :tags, [])

    remaining =
      case conn.query_params["last"] do
        nil -> tags
        last -> tags |> Enum.drop_while(&(&1 != last)) |> Enum.drop(1)
      end

    {page, rest} = Enum.split(remaining, config.page_size)

    conn =
      case {rest, List.last(page)} do
        {[], _} ->
          conn

        {_, last} ->
          [_, repo, _] = Regex.run(~r{^/v2/(.+)/(tags/list)$}, conn.request_path)

          Plug.Conn.put_resp_header(
            conn,
            "link",
            ~s(</v2/#{repo}/tags/list?last=#{URI.encode_www_form(last)}&n=#{config.page_size}>; rel="next")
          )
      end

    json(conn, 200, %{"name" => "repo", "tags" => page})
  end

  defp manifest(conn, data, ref) do
    case Map.fetch(Map.get(data, :manifests, %{}), ref) do
      {:ok, %{digest: digest, body: body}} ->
        conn
        |> Plug.Conn.put_resp_header("docker-content-digest", digest)
        |> json(200, body, "application/vnd.oci.image.index.v1+json")

      :error ->
        json(conn, 404, %{"errors" => [%{"code" => "MANIFEST_UNKNOWN"}]})
    end
  end

  defp blob(conn, data, digest) do
    case Map.fetch(Map.get(data, :blobs, %{}), digest) do
      {:ok, body} -> json(conn, 200, body)
      :error -> json(conn, 404, %{"errors" => [%{"code" => "BLOB_UNKNOWN"}]})
    end
  end

  defp json(conn, status, body, content_type \\ "application/json") do
    conn
    |> Plug.Conn.put_resp_content_type(content_type, nil)
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end
end
