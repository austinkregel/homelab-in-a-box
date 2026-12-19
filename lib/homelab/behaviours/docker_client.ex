defmodule Homelab.Behaviours.DockerClient do
  @moduledoc """
  Behaviour for the low-level Docker Engine API HTTP client.

  `Homelab.Docker.Client` is a thin façade that dispatches to the implementation
  configured at `config :homelab, :docker_client` (defaults to
  `Homelab.Docker.ReqClient`, which talks to the daemon over a Unix socket). In
  tests it is swapped for a Mox mock so the request-building and response-parsing
  logic of every Docker-coupled module can be exercised without a real daemon.
  """

  @type path :: String.t()
  @type opts :: keyword()
  @type body :: term()

  @callback get(path, opts) :: {:ok, term()} | {:error, term()}
  @callback post(path, body, opts) :: {:ok, term()} | {:error, term()}
  @callback delete(path, opts) :: {:ok, term()} | {:error, term()}

  @doc """
  POSTs to an endpoint that answers with a progress stream (an image pull) and returns
  once the stream ends. An event carrying `"error"` fails the call with
  `{:error, {:pull_failed, message}}`: the daemon has already answered 200 by then, so
  that event is the only report of the failure. With `on_event: fun` in `opts`, each
  decoded progress event, the error one included, is handed to `fun`.

  A line of the stream that is not JSON fails the call with
  `{:error, {:undecodable_stream_line, line}}`, and a connection that ends before the
  stream does with `{:error, {:connection_error, reason}}`. Both hold for `build/3` and
  `push/2` too.
  """
  @callback post_stream(path, opts) :: :ok | {:error, term()}
  @callback stream_events(filters :: map(), opts) :: {:ok, term()} | {:error, term()}

  @doc """
  Builds an image from a tar build context, streaming each decoded build event
  (e.g. `%{"stream" => "Step 1/4 ..."}`) to `on_event`. Returns `:ok` on success
  or `{:error, reason}` if the daemon reports a build error or the request fails.
  """
  @callback build(query :: String.t(), context :: binary(), on_event :: (map() -> any())) ::
              :ok | {:error, term()}

  @doc """
  Pushes a local image reference to its registry, streaming each decoded push
  event to `on_event`. `opts` must carry the `X-Registry-Auth` header. Returns
  `:ok` on success or `{:error, reason}` on a push error / failed request.
  """
  @callback push(image :: String.t(), opts) :: :ok | {:error, term()}

  @doc """
  Uploads a raw (uncompressed) tar into a container filesystem at `path`
  (`PUT /containers/{id}/archive`). Used to place config files (e.g. htpasswd)
  into a system container.
  """
  @callback upload_archive(container :: String.t(), path :: String.t(), tar :: binary()) ::
              :ok | {:error, term()}

  @doc """
  GETs `path` and folds `fun` over the body as it arrives, returning the last
  accumulator. Nothing is buffered: the next chunk is read once `fun` has returned, so
  a slow `fun` slows the daemon rather than filling memory.

  `fun` returns `{:cont, acc}`, or `{:halt, reason}` to close the connection and have
  the call return `{:error, reason}`. A connection that ends before the body does is
  `{:error, {:connection_error, reason}}`.
  """
  @callback get_stream(
              path,
              acc,
              fun :: (binary(), acc -> {:cont, acc} | {:halt, term()}),
              opts
            ) :: {:ok, acc} | {:error, term()}
            when acc: term()

  @doc """
  PUTs a tar to `path`, sending each chunk of `chunks` as it is produced. An exception
  raised while producing one closes the connection before the tar's end, and is raised
  to the caller.
  """
  @callback put_stream(path, chunks :: Enumerable.t(), opts) :: :ok | {:error, term()}
end
