defmodule Homelab.Docker.ReqClient do
  @moduledoc """
  The live Docker Engine API client — `Req` over the Unix socket at
  `config :homelab, :docker_socket`, or over TCP to the base URL a test configures.

  It has no daemon of its own to fall back on. `config/config.exs` sets the socket to
  `/var/run/docker.sock` (`config/runtime.exs` takes `DOCKER_SOCKET` when it is set);
  the test environment sets none, so a test reaches a daemon only through the base URL it
  configures, and a request with neither raises.

  The API version is negotiated automatically on first request by querying the
  Docker daemon's version endpoint, so it always matches the running daemon
  rather than a hardcoded constant. Until that endpoint answers, every request
  fails with the reason the lookup failed: `{:connection_error, reason}` when the
  daemon can't be reached, `{:api_version_unavailable, message}` when it answers
  without a version.

  This is the default implementation behind the `Homelab.Docker.Client` façade
  (see `Homelab.Behaviours.DockerClient`).
  """

  @behaviour Homelab.Behaviours.DockerClient

  @doc """
  Returns the configured Docker socket path, or nil when none is configured (the test
  environment).
  """
  def socket_path do
    Application.get_env(:homelab, :docker_socket)
  end

  @doc """
  Base URL for the Docker Engine API. Defaults to `http://localhost` (over the
  Unix socket). Tests set `config :homelab, #{inspect(__MODULE__)}, base_url:`
  to point at a Bypass/Plug server over TCP.
  """
  def base_url, do: override_base_url() || "http://localhost"

  defp override_base_url, do: Application.get_env(:homelab, __MODULE__, [])[:base_url]

  @doc "Clears the negotiated API-version cache (persistent_term). For tests/ops."
  def reset_api_version_cache do
    :persistent_term.erase({__MODULE__, :api_version})
    :ok
  end

  @impl true
  def get(path, opts \\ []) do
    request(:get, path, opts)
  end

  @impl true
  def post(path, body \\ nil, opts \\ []) do
    opts = if body, do: Keyword.put(opts, :json, body), else: opts
    request(:post, path, opts)
  end

  # The daemon answers a pull with 200 as soon as it starts, so a pull that fails after
  # that is reported only as an `"error"` event in the stream. Every stream is decoded
  # for one, whether or not the caller wants the events.
  @impl true
  def post_stream(path, opts \\ []) do
    {on_event, opts} = Keyword.pop(opts, :on_event, fn _event -> :ok end)

    with {:ok, url} <- versioned_url(path) do
      req_opts =
        [method: :post, url: url, retry: false, into: :self, receive_timeout: 600_000]
        |> maybe_add_unix_socket()
        |> Keyword.merge(opts)

      send_stream(req_opts, on_event)
    end
  end

  defp send_stream(req_opts, on_event) do
    case Req.request(req_opts) do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        drain_json_stream(resp, "", on_event, :pull_failed)

      {:ok, %Req.Response{status: 404, body: body}} ->
        {:error, {:not_found, refusal(body)}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, refusal(body)}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  # The body of an answer that is not a stream, decoded as `request/3` has it. `into: :self`
  # leaves it in the mailbox.
  defp refusal(%Req.Response.Async{} = body) do
    text = Enum.join(body)

    case Jason.decode(text) do
      {:ok, decoded} -> decoded
      {:error, _not_json} -> text
    end
  rescue
    error in [Req.TransportError, Req.HTTPError] ->
      "its reason was cut off (#{Exception.message(error)})"
  end

  @impl true
  def build(query, context, on_event) when is_binary(context) and is_function(on_event, 1) do
    with {:ok, url} <- versioned_url("/build?#{query}") do
      base_opts =
        [
          method: :post,
          url: url,
          body: context,
          headers: [{"content-type", "application/x-tar"}],
          retry: false,
          into: :self,
          receive_timeout: 600_000
        ]
        |> maybe_add_unix_socket()

      send_json_stream(base_opts, on_event, :build_failed)
    end
  end

  @impl true
  def push(image, opts \\ []) do
    {name, tag} = split_image_ref(image)

    with {:ok, url} <-
           versioned_url("/images/#{URI.encode(name)}/push?tag=#{URI.encode(tag)}") do
      base_opts =
        [method: :post, url: url, retry: false, into: :self, receive_timeout: 600_000]
        |> maybe_add_unix_socket()

      on_event = Keyword.get(opts, :on_event, fn _ -> :ok end)
      req_opts = Keyword.drop(opts, [:on_event])

      base_opts
      |> Keyword.merge(req_opts)
      |> send_json_stream(on_event, :push_failed)
    end
  end

  defp send_json_stream(req_opts, on_event, error_tag) do
    case Req.request(req_opts) do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        drain_json_stream(resp, "", on_event, error_tag)

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, refusal(body)}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  @impl true
  def upload_archive(container, path, tar) when is_binary(tar) do
    query = URI.encode_query(%{"path" => path})

    case request(:put, "/containers/#{container}/archive?#{query}",
           body: tar,
           headers: [{"content-type", "application/x-tar"}]
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def get_stream(path, acc, fun, opts \\ []) when is_function(fun, 2) do
    with {:ok, url} <- versioned_url(path) do
      [method: :get, url: url, retry: false, raw: true, receive_timeout: 600_000]
      |> maybe_add_unix_socket()
      |> Keyword.merge(opts)
      |> Keyword.put(:into, fold_body(acc, fun))
      |> Req.request()
      |> streamed(acc)
    end
  end

  # The accumulator lives on the response, which is what Req threads from one chunk to
  # the next. Only a 200 carries the stream: any other status carries the daemon's error.
  defp fold_body(initial, fun) do
    fn
      {:data, data}, {req, %Req.Response{status: 200} = resp} ->
        case fun.(data, Req.Response.get_private(resp, :stream_acc, initial)) do
          {:cont, acc} ->
            {:cont, {req, Req.Response.put_private(resp, :stream_acc, acc)}}

          {:halt, reason} ->
            {:halt, {req, Req.Response.put_private(resp, :stream_halted, {:error, reason})}}
        end

      {:data, data}, {req, resp} ->
        {:cont, {req, %{resp | body: resp.body <> data}}}
    end
  end

  defp streamed({:ok, %Req.Response{status: 200} = resp}, initial) do
    case Req.Response.get_private(resp, :stream_halted) do
      {:error, reason} -> {:error, reason}
      nil -> {:ok, Req.Response.get_private(resp, :stream_acc, initial)}
    end
  end

  defp streamed({:ok, %Req.Response{status: 404, body: body}}, _initial),
    do: {:error, {:not_found, body}}

  defp streamed({:ok, %Req.Response{status: status, body: body}}, _initial),
    do: {:error, {:http_error, status, body}}

  defp streamed({:error, reason}, _initial), do: {:error, {:connection_error, reason}}

  @impl true
  def put_stream(path, chunks, opts \\ []) do
    with {:ok, url} <- versioned_url(path) do
      [
        method: :put,
        url: url,
        body: chunks,
        headers: [{"content-type", "application/x-tar"}],
        retry: false,
        receive_timeout: 600_000
      ]
      |> maybe_add_unix_socket()
      |> Keyword.merge(opts)
      |> Req.request()
      |> case do
        {:ok, %Req.Response{status: 200}} -> :ok
        {:ok, %Req.Response{status: 404, body: body}} -> {:error, {:not_found, body}}
        {:ok, %Req.Response{status: status, body: body}} -> {:error, {:http_error, status, body}}
        {:error, reason} -> {:error, {:connection_error, reason}}
      end
    end
  end

  # Splits "registry.example.com/homelab-built/app:1.2" into {name, tag},
  # defaulting the tag to "latest". A ":" only counts as a tag separator when it
  # appears in the final path segment (registry host ports contain ":").
  @doc false
  def split_image_ref(ref) do
    case String.split(ref, "/") do
      [_ | _] = parts ->
        {prefix, last} = {Enum.drop(parts, -1), List.last(parts)}

        case String.split(last, ":", parts: 2) do
          [repo, tag] -> {Enum.join(prefix ++ [repo], "/"), tag}
          [repo] -> {Enum.join(prefix ++ [repo], "/"), "latest"}
        end
    end
  end

  # Drains a `into: :self` response, giving back any message that is NOT part of it.
  #
  # This used to `receive` any message, hand it to `Req.parse_message/2`, and on
  # `:unknown` simply loop — which DISCARDED it. Every foreign message delivered to the
  # caller for the duration of a build or a pull was silently eaten: a PubSub broadcast,
  # a `:DOWN` from a monitor, a LiveView `handle_info`, or — as the flaky test in
  # `req_client_test.exs` kept demonstrating — the caller's own `on_event` callback
  # sending to itself. Whether anything was lost came down to the timing of the next
  # `receive`, which is why it presented as an intermittent "no events arrived".
  #
  # Unknown messages are accumulated and re-sent to the mailbox once the stream is
  # finished, so they are delivered late rather than never. Order among them is
  # preserved; order relative to messages that arrive after the drain is not, which is
  # the honest cost of borrowing the caller's mailbox at all.
  defp drain_json_stream(resp, buffer, on_event, error_tag, foreign \\ []) do
    receive do
      message ->
        case Req.parse_message(resp, message) do
          {:ok, chunks} ->
            process_stream_chunks(chunks, resp, buffer, on_event, error_tag, foreign)

          # The connection ended before the stream did, e.g. the daemon closed it.
          {:error, reason} ->
            requeue(foreign)
            {:error, {:connection_error, reason}}

          :unknown ->
            drain_json_stream(resp, buffer, on_event, error_tag, [message | foreign])
        end
    after
      600_000 ->
        requeue(foreign)
        {:error, :stream_timeout}
    end
  end

  # Put back what was never ours, oldest first.
  defp requeue(foreign) do
    foreign
    |> Enum.reverse()
    |> Enum.each(&send(self(), &1))
  end

  defp process_stream_chunks([], resp, buffer, on_event, error_tag, foreign),
    do: drain_json_stream(resp, buffer, on_event, error_tag, foreign)

  defp process_stream_chunks([:done | _rest], _resp, buffer, on_event, error_tag, foreign) do
    result = emit_json_events(buffer, on_event, error_tag, true)
    requeue(foreign)
    result
  end

  defp process_stream_chunks(
         [{:error, reason} | _rest],
         _resp,
         _buffer,
         _on_event,
         _error_tag,
         foreign
       ) do
    requeue(foreign)
    {:error, reason}
  end

  defp process_stream_chunks([{:data, data} | rest], resp, buffer, on_event, error_tag, foreign) do
    case emit_json_events(buffer <> data, on_event, error_tag, false) do
      {:cont, remaining} ->
        process_stream_chunks(rest, resp, remaining, on_event, error_tag, foreign)

      {:error, _} = err ->
        requeue(foreign)
        err
    end
  end

  defp process_stream_chunks([{:trailers, _} | rest], resp, buffer, on_event, error_tag, foreign),
    do: process_stream_chunks(rest, resp, buffer, on_event, error_tag, foreign)

  # Splits the buffer on newlines, decodes each complete JSON line, and forwards
  # it to `on_event`. A daemon `"error"` event aborts the stream. When `final?`,
  # any trailing (unterminated) line is decoded too. Otherwise the trailing
  # partial line is returned to be completed by the next chunk.
  #
  # The daemon writes every line of a build, push or pull as one JSON object, so a
  # line that does not decode is not the daemon's stream: something in between
  # answered, or the stream was cut part way through a line. Either may be the
  # error event itself, so it fails the stream rather than being passed over.
  defp emit_json_events(buffer, on_event, error_tag, final?) do
    {lines, rest} =
      case String.split(buffer, "\n") do
        [] -> {[], ""}
        parts -> {Enum.drop(parts, -1), List.last(parts)}
      end

    lines = if final? and rest != "", do: lines ++ [rest], else: lines

    result =
      Enum.reduce_while(lines, :ok, fn line, _acc ->
        line = String.trim(line)

        cond do
          line == "" ->
            {:cont, :ok}

          true ->
            case Jason.decode(line) do
              {:ok, %{"error" => msg} = event} ->
                on_event.(event)
                {:halt, {:error, {error_tag, msg}}}

              {:ok, event} ->
                on_event.(event)
                {:cont, :ok}

              {:error, _} ->
                {:halt, {:error, {:undecodable_stream_line, line}}}
            end
        end
      end)

    case result do
      :ok when final? -> :ok
      :ok -> {:cont, rest}
      {:error, _} = err -> err
    end
  end

  @impl true
  def stream_events(filters \\ %{}, _opts \\ []) do
    encoded_filters = Jason.encode!(filters)

    with {:ok, url} <- versioned_url("/events?filters=#{URI.encode(encoded_filters)}") do
      [method: :get, url: url, retry: false, into: :self, receive_timeout: :infinity]
      |> maybe_add_unix_socket()
      |> open_event_stream()
    end
  end

  defp open_event_stream(req_opts) do
    case Req.request(req_opts) do
      {:ok, %Req.Response{status: 200} = resp} ->
        {:ok, resp}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, refusal(body)}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  @impl true
  def delete(path, opts \\ []) do
    request(:delete, path, opts)
  end

  defp request(method, path, opts) do
    with {:ok, url} <- versioned_url(path) do
      [method: method, url: url, retry: false]
      |> maybe_add_unix_socket()
      |> Keyword.merge(opts)
      |> send_request()
    end
  end

  defp send_request(req_opts) do
    case req_opts |> Req.new() |> traced() |> Req.request() do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: 304}} ->
        {:ok, :not_modified}

      {:ok, %Req.Response{status: 404, body: body}} ->
        {:error, {:not_found, body}}

      {:ok, %Req.Response{status: 409, body: body}} ->
        {:error, {:conflict, body}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, body}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  # A client span per request/response call when traces are exported. The streaming
  # calls (pull, build, push, events) are not traced: their span would last as long as
  # the stream. `Homelab.Observability.RootSampler` keeps a Docker call's span only
  # inside a trace something else started.
  defp traced(%Req.Request{method: method} = request) do
    if Homelab.Observability.current().traces do
      OpentelemetryReq.attach(request,
        span_name: "docker #{method |> to_string() |> String.upcase()}"
      )
    else
      request
    end
  end

  defp versioned_url(path) do
    with {:ok, version} <- api_version() do
      {:ok, "#{base_url()}/#{version}#{path}"}
    end
  end

  defp api_version do
    case :persistent_term.get({__MODULE__, :api_version}, nil) do
      nil -> fetch_and_cache_api_version()
      version -> {:ok, version}
    end
  end

  # Only an answer is cached. A failed lookup is returned to the caller and asked again
  # on the next request: a version guessed during one bad moment (the daemon still
  # starting, a proxy refusing the path) would otherwise be used for the life of the VM.
  # Req's own receive timeout bounds the wait on a daemon that accepts the connection
  # and never answers.
  defp fetch_and_cache_api_version do
    req_opts =
      [method: :get, url: "#{base_url()}/version", retry: false]
      |> maybe_add_unix_socket()

    case Req.request(req_opts) do
      {:ok, %Req.Response{status: 200, body: %{"ApiVersion" => v}}}
      when is_binary(v) and v != "" ->
        version = "v#{v}"
        :persistent_term.put({__MODULE__, :api_version}, version)
        {:ok, version}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:api_version_unavailable, version_failure_message(status, body)}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  defp version_failure_message(status, body) do
    "Docker answered GET /version with HTTP #{status} and no API version " <>
      "(#{inspect(body, limit: 20, printable_limit: 300)}). Every request to the daemon " <>
      "names the API version it speaks, so none is sent until /version answers. If a " <>
      "socket proxy sits in front of Docker, allow GET /version through it."
  end

  defp maybe_add_unix_socket(opts) do
    # When a base_url override is configured (tests point at a TCP Bypass server),
    # do not attach a Unix socket — the two are mutually exclusive.
    cond do
      override_base_url() != nil -> opts
      path = socket_path() -> Keyword.put(opts, :unix_socket, path)
      true -> raise no_daemon_message()
    end
  end

  defp no_daemon_message do
    "#{inspect(__MODULE__)} has no Docker daemon to send a request to: neither " <>
      "`config :homelab, #{inspect(__MODULE__)}, base_url:` nor " <>
      "`config :homelab, :docker_socket` is set. config/config.exs sets the socket " <>
      "outside the test environment; a test that needs a daemon sets the base URL " <>
      "(see Homelab.SwarmTestDaemon)."
  end
end
