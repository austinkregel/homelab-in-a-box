defmodule Homelab.Deployments.ImageOrigin do
  @moduledoc """
  Whether an image can come from a registry, and so what a failed pull of it means.

  A pull that could have fetched a newer image and did not is a failed deploy. Running
  the copy already on the host would report an update that never happened. An image no
  registry has is different: there is nothing newer to fetch, so the host's copy IS the
  image, and failing the deploy over it would make it undeployable for good. That is
  the case for an adopted container whose image was built on the host (a compose
  `build:` stanza, Laravel Sail) or that was created from a bare image id.

  So the question is asked of the registry, not of the template's label, and the answer
  is recorded on the template as `image_origin`:

    * `:registry` — a registry serves this ref. A failed pull fails the deploy.
    * `:host_only` — no registry has it. A failed pull deploys the host's copy, and
      fails if the host does not have one either.
    * nil — not established yet. The registry is asked the first time a pull fails,
      and the answer is recorded.

  An `image_override` always counts as `:registry` (see `SpecBuilder`): an operator
  who names a ref wants that ref.

  ## What counts as "not in any registry"

  Only definite answers. Per the OCI Distribution spec, a HEAD on
  `/v2/<name>/manifests/<reference>` "MUST return `200 OK`" for an existing manifest,
  and "If the ... manifest is not found in the repository, the response code MUST be
  `404 Not Found`" (error codes `NAME_UNKNOWN`, `MANIFEST_UNKNOWN`). So:

    * a ref written as a bare image id (`sha256:<64 hex>`) — no registry names images
      that way;
    * 404 on the manifest;
    * 401 on the manifest, for a ref with NO registry host (a Docker Hub name) that was
      asked anonymously. Docker Hub answers 401 `UNAUTHORIZED` rather than 404 for a
      repository that does not exist (checked: an anonymous token for
      `library/<nonexistent>` gets 401 on the manifest HEAD, while a missing tag on
      `library/nginx` gets 404), so an anonymous 401 there is Hub saying it has
      nothing it will serve us — and the daemon, pulling anonymously too, cannot get it
      either.

  Everything else is not an answer: a network error, a timeout, a 5xx, a 401 or 403
  from a named registry host (a private repository looks exactly like that), a failed
  token exchange. Nothing is recorded and the deploy fails, saying the registry could
  not be checked.
  """

  require Logger

  import Ecto.Query

  alias Homelab.Catalog.{AppTemplate, ImageRef}
  alias Homelab.Docker.{Image, RegistryAuth}
  alias Homelab.Registries.Distribution
  alias Homelab.Repo

  @type origin :: :registry | :host_only

  @typedoc "What a spec's `image_source` says about its image."
  @type source :: :registry | :host_only | {:undetermined, template_id :: integer()}

  @doc """
  Asks the image's registry whether it serves `image`.

  `{:ok, :registry}` or `{:ok, :host_only}` for a definite answer;
  `{:error, reason}` when there is none (see the moduledoc for which is which).
  """
  @spec probe(String.t()) :: {:ok, origin()} | {:error, term()}
  def probe(image) when is_binary(image) do
    if image_id?(image) do
      {:ok, :host_only}
    else
      with {:ok, session} <- Distribution.connect(image),
           {:ok, _digest} <- Distribution.digest(session) do
        {:ok, :registry}
      else
        # The manifest answered 200; only the digest header was missing. Existence is
        # what was asked.
        {:error, :missing_digest_header} -> {:ok, :registry}
        {:error, :not_found} -> {:ok, :host_only}
        {:error, {:unauthorized, 401} = reason} -> anonymous_hub_refusal(image, reason)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  What a failed pull of `image` means for a spec whose `image_source` is `source`.

  `:ok` when the deploy should go ahead on the host's copy; otherwise the error that
  fails it. `pull_reason` is the daemon's reason and leads every error, so it is the
  deployment's failure reason.
  """
  @spec after_failed_pull(String.t(), source(), term(), String.t()) :: :ok | {:error, term()}
  def after_failed_pull(image, :host_only, pull_reason, log_prefix) do
    if Image.present?(image) do
      Logger.info(
        "#{log_prefix} #{image} is in no registry (pull: #{inspect(pull_reason)}); deploying the host's copy"
      )

      :ok
    else
      Logger.error("#{log_prefix} #{image} is in no registry and not on this host")
      {:error, {:pull_failed, image, pull_reason}}
    end
  end

  def after_failed_pull(image, {:undetermined, template_id}, pull_reason, log_prefix) do
    case probe(image) do
      {:ok, origin} ->
        :ok = record(template_id, image, origin)
        after_failed_pull(image, origin, pull_reason, log_prefix)

      {:error, check_reason} ->
        Logger.error(
          "#{log_prefix} Failed to pull #{image}: #{inspect(pull_reason)}; could not reach its registry to check whether it serves it: #{inspect(check_reason)}"
        )

        {:error, {:pull_failed, image, pull_reason, {:registry_check_failed, check_reason}}}
    end
  end

  def after_failed_pull(image, :registry, pull_reason, log_prefix) do
    Logger.error("#{log_prefix} Failed to pull image #{image}: #{inspect(pull_reason)}")
    {:error, {:pull_failed, image, pull_reason}}
  end

  @doc """
  Records `origin` on the template, but only while the template still runs `image`:
  the answer is about that ref, and a template re-pointed meanwhile must not inherit it.
  """
  @spec record(integer(), String.t(), origin()) :: :ok
  def record(template_id, image, origin) when origin in [:registry, :host_only] do
    {_count, _} =
      AppTemplate
      |> where([t], t.id == ^template_id and t.image == ^image)
      |> Repo.update_all(
        set: [
          image_origin: origin,
          updated_at: NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)
        ]
      )

    :ok
  end

  # A bare content id. A 12-character short id is NOT treated as one: it is also a
  # valid Docker Hub repository name, and the registry can answer for that.
  defp image_id?(image), do: String.match?(String.trim(image), ~r/^sha256:[0-9a-f]{64}$/)

  defp anonymous_hub_refusal(image, reason) do
    case ImageRef.parse(image) do
      {:ok, %{registry: nil}} ->
        if RegistryAuth.auth_config_for_ref(image) == nil,
          do: {:ok, :host_only},
          else: {:error, reason}

      _ ->
        {:error, reason}
    end
  end
end
