defmodule Homelab.FakeS3 do
  @moduledoc """
  An object store that speaks as much of S3 as `Homelab.Backups.Targets.S3` uses: multipart
  uploads, ranges, HEAD, listing and deletion. Objects are kept in memory.

  `Homelab.Backups.Targets.S3Test` holds the target's requests to S3's rules. This is for
  tests that need somewhere for whole backups to be.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Homelab.Backups.TargetConfig
  alias Homelab.Settings

  @bucket "backups"

  @doc """
  Starts one and returns the target's configuration for it, with the store under `:store`.

    * `:prefix` - the prefix in the configuration
    * `:bypass` - the server to answer on, of a test that answers some requests itself
    * `:page` - how many keys a listing gives at once
  """
  def start!(opts \\ []) do
    bypass = opts[:bypass] || Bypass.open()

    state = %{
      objects: %{},
      uploads: %{},
      classes: %{},
      page: Keyword.get(opts, :page, 1000),
      refuse: fn _method, _key -> false end
    }

    store = start_supervised!({Agent, fn -> state end})

    Bypass.stub(bypass, :any, :any, &handle(&1, store))

    %{
      endpoint: "http://localhost:#{bypass.port}",
      bucket: @bucket,
      region: "us-east-1",
      access_key_id: "AKIAEXAMPLE",
      secret_access_key: "secret",
      prefix: Keyword.get(opts, :prefix, "hiab"),
      retry: false,
      store: store
    }
  end

  @doc "Makes `config` the destination in Settings."
  def configure!(config) do
    keys = TargetConfig.settings_keys()

    {:ok, _} = Settings.set(keys.kind, "s3", category: "backups")

    fields = ~w(endpoint bucket region prefix access_key_id secret_access_key storage_class)a

    for field <- fields,
        do: {:ok, _} = Settings.set(keys.s3[field], config[field] || "", category: "backups")

    :ok
  end

  @doc "The stored objects' keys, with the configured prefix, in order."
  def keys(%{store: store}), do: Agent.get(store, &(&1.objects |> Map.keys() |> Enum.sort()))

  @doc "The storage class each object was written with, by key: nil for the bucket's own."
  def classes(%{store: store}), do: Agent.get(store, & &1.classes)

  @doc "The keys of the multipart uploads that were neither completed nor ended, in order."
  def uploads(%{store: store}),
    do: Agent.get(store, fn %{uploads: uploads} -> uploads |> Map.values() |> keys_of() end)

  defp keys_of(uploads), do: uploads |> Enum.map(& &1.key) |> Enum.sort()

  @doc "Answers 403 to every request `refuse` is true for, given its method and key."
  def refuse(%{store: store}, refuse), do: Agent.update(store, &%{&1 | refuse: refuse})

  defp handle(conn, store) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 50_000_000)
    [@bucket | path] = Enum.map(conn.path_info, &URI.decode/1)
    key = Enum.join(path, "/")
    query = URI.decode_query(conn.query_string)

    cond do
      # A space is signed as `%20`, so sent as `+` it does not match the signature.
      String.contains?(conn.query_string, "+") ->
        Plug.Conn.resp(conn, 403, "<Error><Code>SignatureDoesNotMatch</Code></Error>")

      Agent.get(store, & &1.refuse).(conn.method, key) ->
        Plug.Conn.resp(conn, 403, "<Error><Code>AccessDenied</Code></Error>")

      true ->
        answer(conn.method, conn, key, query, body, store)
    end
  end

  defp answer("POST", conn, key, %{"uploads" => _}, _body, store) do
    id = "upload-#{System.unique_integer([:positive])}"
    class = conn |> Plug.Conn.get_req_header("x-amz-storage-class") |> List.first()

    Agent.update(store, fn state ->
      state = put_in(state.uploads[id], %{key: key, parts: %{}})
      put_in(state.classes[key], class)
    end)

    Plug.Conn.resp(conn, 200, "<UploadId>#{id}</UploadId>")
  end

  defp answer("GET", conn, _bucket, %{"uploads" => _, "prefix" => prefix}, _body, store) do
    listing =
      for {id, %{key: key}} <- Agent.get(store, & &1.uploads),
          String.starts_with?(key, prefix),
          into: "",
          do: "<Upload><Key>#{escape(key)}</Key><UploadId>#{id}</UploadId></Upload>"

    Plug.Conn.resp(
      conn,
      200,
      "<ListMultipartUploadsResult>#{listing}</ListMultipartUploadsResult>"
    )
  end

  defp answer("PUT", conn, _key, %{"uploadId" => id, "partNumber" => number}, body, store) do
    Agent.update(store, &put_in(&1.uploads[id].parts[String.to_integer(number)], body))

    conn
    |> Plug.Conn.put_resp_header("etag", ~s("part-#{number}"))
    |> Plug.Conn.resp(200, "")
  end

  defp answer("PUT", conn, key, _query, body, store) do
    Agent.update(store, &put_in(&1.objects[key], body))
    Plug.Conn.resp(conn, 200, "")
  end

  defp answer("POST", conn, key, %{"uploadId" => id}, _body, store) do
    Agent.update(store, fn state ->
      {%{parts: parts}, state} = pop_in(state.uploads[id])
      object = parts |> Enum.sort() |> Enum.map_join("", &elem(&1, 1))
      put_in(state.objects[key], object)
    end)

    Plug.Conn.resp(conn, 200, ~s(<ETag>"done"</ETag>))
  end

  defp answer("DELETE", conn, _key, %{"uploadId" => id}, _body, store) do
    Agent.update(store, fn state -> state |> pop_in([:uploads, id]) |> elem(1) end)
    Plug.Conn.resp(conn, 204, "")
  end

  defp answer("DELETE", conn, key, _query, _body, store) do
    Agent.update(store, fn state -> state |> pop_in([:objects, key]) |> elem(1) end)
    Plug.Conn.resp(conn, 204, "")
  end

  # The token is the last key given, in a form that has to be encoded in a query.
  defp answer("GET", conn, _bucket, %{"list-type" => "2", "prefix" => prefix} = query, _, store) do
    %{objects: objects, page: page} = Agent.get(store, & &1)
    given = String.trim_trailing(query["continuation-token"] || "", "+/=")

    {listed, rest} =
      objects
      |> Enum.filter(fn {key, _} -> String.starts_with?(key, prefix) and key > given end)
      |> Enum.sort()
      |> Enum.split(page)

    listing =
      for {key, object} <- listed,
          into: "",
          do: "<Contents><Key>#{escape(key)}</Key><Size>#{byte_size(object)}</Size></Contents>"

    next =
      if rest != [] do
        {last, _} = List.last(listed)
        "<NextContinuationToken>#{escape(last)}+/=</NextContinuationToken>"
      end

    Plug.Conn.resp(
      conn,
      200,
      "<ListBucketResult><IsTruncated>#{rest != []}</IsTruncated>#{next}#{listing}</ListBucketResult>"
    )
  end

  defp answer(method, conn, key, _query, _body, store) when method in ["GET", "HEAD"] do
    case Agent.get(store, & &1.objects[key]) do
      nil -> Plug.Conn.resp(conn, 404, "")
      object -> give(conn, object, Plug.Conn.get_req_header(conn, "range"))
    end
  end

  # Stores name a character or give its number, in either form.
  defp escape(text) do
    names = %{"&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\"" => "&#34;", "'" => "&#x27;"}
    String.replace(text, Map.keys(names), &names[&1])
  end

  defp give(conn, object, []), do: Plug.Conn.resp(conn, 200, object)

  defp give(conn, object, ["bytes=" <> range]) do
    [from, to] = range |> String.split("-") |> Enum.map(&String.to_integer/1)
    size = byte_size(object)

    if from >= size,
      do: Plug.Conn.resp(conn, 416, ""),
      else: Plug.Conn.resp(conn, 206, binary_part(object, from, min(to, size - 1) - from + 1))
  end
end
