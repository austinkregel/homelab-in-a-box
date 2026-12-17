defmodule Homelab.Docker.Image do
  @moduledoc """
  Image presence in the daemon's local store.

  Exists for one reason: **not every image has a registry to be pulled from.** An
  adopted container is, by definition, already running its image — and for any stack
  that builds its own (a Laravel Sail app, a compose `build:` stanza, anything from
  the Workbench), that image exists ONLY in the local store. Pulling it fails with an
  auth or not-found error from a registry that never had it, and the cutover rolls
  back on an image the daemon was holding the whole time.

  The `homelab-built/` prefix used to be the only exception, which covered our own
  builds and nothing else.

  ## When the drivers consult this

  Only after a failed pull of an image no registry has — a template whose
  `image_origin` is `:host_only`. See `Homelab.Deployments.ImageOrigin`.

  It used to be consulted on *every* pull failure, which made the question "did the
  daemon happen to already hold something under this ref?" rather than "is this image
  supposed to come from a registry?". Those differ in exactly the case that matters:
  changing a deployment's version. The new tag fails to pull, the daemon still holds
  the OLD image under a ref that resolves, the deploy reports success, and the
  operator is told they upgraded when they did not. A `:registry` image now fails
  loudly instead.

  ## Which image a reference names

  `id/1` answers with the image id the reference names in the local store. A pull
  reports it, so a release that pulls an image before it replaces anything can deploy
  that same image later without asking the registry again (see the orchestrators'
  `pull/1` and `ReleaseSteps.PullImage`).
  """

  alias Homelab.Docker.Client

  @doc """
  True when the daemon already holds this image locally.

  Docker resolves the same defaults here as it does on `run` (a bare `foo` means
  `foo:latest`), so the reference is passed through as the operator wrote it.
  """
  def present?(image) when is_binary(image) do
    case Client.get(inspect_path(image)) do
      {:ok, body} when is_map(body) -> true
      _ -> false
    end
  end

  def present?(_image), do: false

  @doc """
  The id (`sha256:…`) of the image the daemon holds under `image`.

  `{:error, {:image_not_on_host, image, reason}}` when the daemon has no such image or
  cannot be asked.
  """
  def id(image) when is_binary(image) do
    case Client.get(inspect_path(image)) do
      {:ok, %{"Id" => id}} when is_binary(id) -> {:ok, id}
      {:ok, body} -> {:error, {:unexpected_image_inspect_body, image, body}}
      {:error, reason} -> {:error, {:image_not_on_host, image, reason}}
    end
  end

  defp inspect_path(image), do: "/images/#{URI.encode(image, &URI.char_unreserved?/1)}/json"
end
