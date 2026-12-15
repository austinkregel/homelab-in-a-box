defmodule Homelab.Registries.Distribution do
  @moduledoc """
  A client for the OCI Distribution API (`/v2/`) that every container registry serves.

  One code path for Docker Hub, GHCR, lscr.io, Quay, ECR Public, GitLab's registry and
  the self-hosted one. Nothing here knows a registry by name: each one is asked for
  `/v2/`, and the `WWW-Authenticate` challenge it answers with names its own token
  service. Verified against all six of those before this was written; the per-vendor
  APIs it replaced did not hold up -- GitHub's packages API refuses anonymous callers
  even for public images, and Docker Hub's tag API stops anonymous paging at 1,000 tags
  (`php` has over 16,000).

  ## The one special case

  Docker Hub's image names are not its API names: `nginx` is `library/nginx` on
  `registry-1.docker.io`. `Homelab.Catalog.ImageRef` already knows that rule, so it is
  applied once, in `connect/1`.

  ## Credentials

  The same credentials the daemon pulls with (`Homelab.Docker.RegistryAuth`) are sent
  to the token service, so a private image lists and resolves exactly when it would
  pull. Without them the token service still hands out a token -- an anonymous one,
  which the registry then refuses for a private repo. That refusal comes back as
  `{:error, {:unauthorized, status}}`, never as an empty tag list.

  ## Failures are returned, not retried

  Requests are made with `retry: false`. A daily update check and a settings page
  both want to know a registry did not answer, not to wait out a backoff for it.
  """

  alias Homelab.Catalog.ImageRef
  alias Homelab.Docker.RegistryAuth

  @docker_hub_url "https://registry-1.docker.io"

  @manifest_types [
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json"
  ]

  # 200 pages of 1,000 is 200,000 tags, an order of magnitude past the largest repo
  # seen (php, ~16,500). A registry still handing out `next` links past that is
  # looping, and saying so beats walking forever.
  @page_size 1000
  @max_pages 200

  @enforce_keys [:base_url, :repository, :reference, :auth]
  defstruct [:base_url, :repository, :reference, :auth]

  @type auth :: nil | {:bearer, String.t()} | {:basic, String.t()}

  @type t :: %__MODULE__{
          base_url: String.t(),
          repository: String.t(),
          reference: String.t(),
          auth: auth()
        }

  @type error ::
          :invalid_reference
          | {:unreachable, term()}
          | {:unauthorized, pos_integer()}
          | :not_found
          | {:http_error, pos_integer()}
          | {:token_failed, pos_integer() | term()}
          | {:credentials_required, String.t()}
          | {:unsupported_challenge, String.t()}
          | :missing_digest_header
          | :too_many_pages

  @doc """
  Resolves an image reference to its registry and authenticates for pulling from it.

  The returned session's `reference` is what the ref names: its digest if pinned, else
  its tag, else `latest` -- Docker's own default for a ref written without one.
  """
  @spec connect(String.t()) :: {:ok, t()} | {:error, error()}
  def connect(image_ref) when is_binary(image_ref) do
    with {:ok, endpoint} <- endpoint(image_ref),
         {:ok, auth} <- authenticate(endpoint.base_url, endpoint.repository, image_ref) do
      {:ok, struct!(__MODULE__, Map.put(endpoint, :auth, auth))}
    end
  end

  @doc """
  Where an image reference lives: registry base URL, repository path and reference.
  No network. Public so callers and tests can see the routing decision on its own.
  """
  @spec endpoint(String.t()) ::
          {:ok, %{base_url: String.t(), repository: String.t(), reference: String.t()}}
          | {:error, :invalid_reference}
  def endpoint(image_ref) when is_binary(image_ref) do
    with {:ok, %{registry: registry, tag: tag, digest: digest}} <- ImageRef.parse(image_ref),
         {:ok, repository} <- ImageRef.registry_repo(image_ref) do
      {:ok,
       %{
         base_url:
           if(ImageRef.docker_hub?(registry), do: docker_hub_url(), else: url_for(registry)),
         repository: repository,
         reference: digest || tag || "latest"
       }}
    else
      {:error, :invalid} -> {:error, :invalid_reference}
    end
  end

  @doc "Every tag in the repository, in the order the registry lists them."
  @spec tags(t()) :: {:ok, [String.t()]} | {:error, error()}
  def tags(%__MODULE__{} = session) do
    first = "#{session.base_url}/v2/#{session.repository}/tags/list?n=#{@page_size}"
    walk_tags(session, first, [], 0)
  end

  defp walk_tags(_session, _url, _acc, @max_pages), do: {:error, :too_many_pages}

  defp walk_tags(session, url, acc, page) do
    with {:ok, response} <- request(session, :get, url, []),
         :ok <- expect_ok(response) do
      tags = List.wrap(body_map(response)["tags"])
      acc = [tags | acc]

      case next_link(response) do
        nil -> {:ok, acc |> Enum.reverse() |> List.flatten()}
        next -> walk_tags(session, absolute(session.base_url, next), acc, page + 1)
      end
    end
  end

  @doc """
  The content digest the registry serves for `reference` (default: the session's own),
  from a HEAD request -- which Docker Hub does not count against its pull limit.

  For a multi-platform image this is the index digest, the same value the daemon
  records in `RepoDigests` when it pulls by tag.
  """
  @spec digest(t(), String.t() | nil) :: {:ok, String.t()} | {:error, error()}
  def digest(%__MODULE__{} = session, reference \\ nil) do
    url = manifest_url(session, reference || session.reference)

    with {:ok, response} <- request(session, :head, url, accept: @manifest_types),
         :ok <- expect_ok(response) do
      case Req.Response.get_header(response, "docker-content-digest") do
        [digest | _] -> {:ok, digest}
        [] -> {:error, :missing_digest_header}
      end
    end
  end

  @doc "A manifest (single image or index) as decoded JSON."
  @spec manifest(t(), String.t() | nil, [String.t()]) :: {:ok, map()} | {:error, error()}
  def manifest(%__MODULE__{} = session, reference \\ nil, accept \\ @manifest_types) do
    url = manifest_url(session, reference || session.reference)

    with {:ok, response} <- request(session, :get, url, accept: accept),
         :ok <- expect_ok(response) do
      decode_json(response)
    end
  end

  @doc "A blob (e.g. an image config) as decoded JSON."
  @spec json_blob(t(), String.t()) :: {:ok, map()} | {:error, error() | {:not_json, binary()}}
  def json_blob(%__MODULE__{} = session, digest) do
    url = "#{session.base_url}/v2/#{session.repository}/blobs/#{digest}"

    with {:ok, response} <- request(session, :get, url, []),
         :ok <- expect_ok(response) do
      decode_json(response)
    end
  end

  # ------------------------------------------------------------------
  # Authentication
  # ------------------------------------------------------------------

  defp authenticate(base_url, repository, image_ref) do
    case Req.get("#{base_url}/v2/", req_options()) do
      {:ok, %{status: 200}} ->
        {:ok, nil}

      {:ok, %{status: 401} = response} ->
        response
        |> Req.Response.get_header("www-authenticate")
        |> List.first("")
        |> answer_challenge(repository, image_ref, base_url)

      {:ok, %{status: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:unreachable, reason}}
    end
  end

  defp answer_challenge("Bearer " <> params, repository, image_ref, _base_url) do
    params = challenge_params(params)
    credentials = credentials(image_ref)

    query =
      [service: params["service"], scope: "repository:#{repository}:pull"]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    opts = req_options(params: query) ++ basic_auth_option(credentials)

    case Req.get(params["realm"], opts) do
      {:ok, %{status: 200} = response} ->
        case body_map(response) do
          %{"token" => token} when is_binary(token) -> {:ok, {:bearer, token}}
          %{"access_token" => token} when is_binary(token) -> {:ok, {:bearer, token}}
          _ -> {:error, {:token_failed, :no_token_in_response}}
        end

      {:ok, %{status: status}} ->
        {:error, {:token_failed, status}}

      {:error, reason} ->
        {:error, {:unreachable, reason}}
    end
  end

  defp answer_challenge("Basic " <> _params, _repository, image_ref, base_url) do
    case credentials(image_ref) do
      nil -> {:error, {:credentials_required, URI.parse(base_url).host}}
      userpass -> {:ok, {:basic, userpass}}
    end
  end

  defp answer_challenge(challenge, _repository, _image_ref, _base_url),
    do: {:error, {:unsupported_challenge, challenge}}

  defp challenge_params(params) do
    ~r/(\w+)="([^"]*)"/
    |> Regex.scan(params)
    |> Map.new(fn [_, key, value] -> {key, value} end)
  end

  defp credentials(image_ref) do
    case RegistryAuth.auth_config_for_ref(image_ref) do
      %{"username" => username, "password" => password} -> "#{username}:#{password}"
      _ -> nil
    end
  end

  defp basic_auth_option(nil), do: []
  defp basic_auth_option(userpass), do: [auth: {:basic, userpass}]

  # ------------------------------------------------------------------
  # Requests
  # ------------------------------------------------------------------

  defp request(session, method, url, opts) do
    headers =
      case opts[:accept] do
        nil -> []
        types -> [{"accept", Enum.join(types, ", ")}]
      end

    req_opts =
      req_options(method: method, url: url, headers: headers) ++ auth_option(session.auth)

    case Req.request(req_opts) do
      {:ok, response} -> {:ok, response}
      {:error, reason} -> {:error, {:unreachable, reason}}
    end
  end

  defp auth_option(nil), do: []
  defp auth_option({:bearer, token}), do: [auth: {:bearer, token}]
  defp auth_option({:basic, userpass}), do: [auth: {:basic, userpass}]

  defp req_options(extra \\ []) do
    [retry: false, receive_timeout: 15_000] ++ extra
  end

  defp expect_ok(%{status: status}) when status in 200..299, do: :ok

  defp expect_ok(%{status: status}) when status in [401, 403],
    do: {:error, {:unauthorized, status}}

  defp expect_ok(%{status: 404}), do: {:error, :not_found}
  defp expect_ok(%{status: status}), do: {:error, {:http_error, status}}

  defp manifest_url(session, reference),
    do: "#{session.base_url}/v2/#{session.repository}/manifests/#{reference}"

  # Req decodes `application/json` and `+json` bodies itself; a registry that labels
  # JSON as something else arrives as a binary.
  defp decode_json(%{body: body}) when is_map(body), do: {:ok, body}

  defp decode_json(%{body: body}) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> {:error, {:not_json, String.slice(body, 0, 200)}}
    end
  end

  defp body_map(%{body: body}) when is_map(body), do: body

  defp body_map(%{body: body}) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp body_map(_), do: %{}

  # `Link: </v2/<repo>/tags/list?last=...&n=...>; rel="next"`. The target is usually a
  # path on the same registry, occasionally absolute.
  defp next_link(response) do
    response
    |> Req.Response.get_header("link")
    |> Enum.find_value(fn value ->
      case Regex.run(~r/<([^>]+)>\s*;\s*rel="?next"?/, value) do
        [_, target] -> target
        nil -> nil
      end
    end)
  end

  defp absolute(base_url, "/" <> _ = path), do: base_url <> path
  defp absolute(_base_url, url), do: url

  # ------------------------------------------------------------------
  # Endpoints
  # ------------------------------------------------------------------

  defp docker_hub_url do
    Application.get_env(:homelab, __MODULE__, [])[:docker_hub_url] || @docker_hub_url
  end

  # Loopback registries are plain HTTP, the same default the daemon applies to them.
  defp url_for(host) do
    if loopback?(host), do: "http://" <> host, else: "https://" <> host
  end

  defp loopback?(host) do
    hostname = host |> String.split(":") |> hd()
    hostname in ["localhost", "127.0.0.1"]
  end
end
