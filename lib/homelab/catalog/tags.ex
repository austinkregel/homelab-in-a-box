defmodule Homelab.Catalog.Tags do
  @moduledoc """
  Which versions of an image an operator can actually choose.

  Asks the image's own registry through the OCI Distribution API
  (`Homelab.Registries.Distribution`), so every registry the daemon can pull from can
  be listed -- Docker Hub, GHCR, lscr.io, Quay, ECR Public, self-hosted -- with the
  same credentials the daemon pulls with. This replaced per-vendor drivers: GitHub's
  packages API refused anonymous callers even for public images, so GHCR never listed
  without a token, and Docker Hub's tag API stops anonymous paging at 1,000 tags.

  ## Order

  The registry lists tags in its own order (usually lexical, without dates), so the
  order here is by version, via `Homelab.Catalog.ImageTag` and Composer's comparison:

    1. tags of the **same variant** as the one deployed, newest version first -- the
       choices that are a version change rather than a different image;
    2. versioned tags of other variants, newest first;
    3. tags that name no version (`latest`, `bookworm`, commit hashes), alphabetically.

  A deployed tag that names no version (`latest`) says nothing about its variant, so
  no variant is preferred and every versioned tag is ordered by version alone.

  ## Prereleases

  Alpha, beta, RC and dev tags are left out unless asked for, because someone on a
  stable release is not choosing between it and a beta. The default comes from the
  deployed tag: a deployment already on a prerelease sees prereleases.

  ## Failure

  `{:error, :unsupported}` means there is nothing to ask: a digest-pinned or malformed
  reference. Anything else is a registry that was asked and did not answer, and is
  returned as such -- the page shows it, and the free-text field still works.

  Which client is asked is `config :homelab, :registry_client` (default
  `Homelab.Registries.Distribution`), so tests never reach a real registry unless they
  point one at a fake.
  """

  alias Homelab.Catalog.{ImageRef, ImageTag, Version}
  alias Homelab.Registries.Distribution

  @default_limit 50

  @doc """
  Tags available for an image reference, ordered as described in the moduledoc.

  Options: `:limit` (default #{@default_limit}); `:prereleases` (default
  `prereleases_by_default?(image_ref)`).
  """
  @spec available_for(String.t(), keyword()) ::
          {:ok, [ImageTag.t()]} | {:error, :unsupported | Distribution.error()}
  def available_for(image_ref, opts \\ []) when is_binary(image_ref) do
    if supported?(image_ref) do
      with {:ok, session} <- client().connect(image_ref),
           {:ok, tags} <- client().tags(session) do
        current = current(image_ref)
        prereleases? = Keyword.get(opts, :prereleases, current.prerelease?)

        {:ok,
         tags
         |> Enum.map(&ImageTag.parse/1)
         |> Enum.reject(&(not prereleases? and ImageTag.prerelease?(&1)))
         |> order(current.tag)
         |> Enum.take(Keyword.get(opts, :limit, @default_limit))}
      end
    else
      {:error, :unsupported}
    end
  end

  @doc """
  Whether `available_for/2` lists prereleases when not told: true when the deployed
  tag is itself one.
  """
  @spec prereleases_by_default?(String.t()) :: boolean()
  def prereleases_by_default?(image_ref) when is_binary(image_ref),
    do: current(image_ref).prerelease?

  defp current(image_ref) do
    tag = ImageTag.parse(ImageRef.tag(image_ref) || "latest")
    %{tag: tag, prerelease?: ImageTag.prerelease?(tag)}
  end

  @doc """
  True when the reference names a tag whose siblings can be listed: it parses and is
  not pinned to a digest. Says nothing about whether the registry will answer.
  """
  @spec supported?(String.t() | nil) :: boolean()
  def supported?(image_ref) when is_binary(image_ref) do
    match?({:ok, %{digest: nil}}, ImageRef.parse(image_ref))
  end

  def supported?(_image_ref), do: false

  defp order(tags, current) do
    {versioned, unversioned} = Enum.split_with(tags, &ImageTag.versioned?/1)
    {same_variant, other_variant} = Enum.split_with(versioned, &(&1.variant == current.variant))

    newest_first(same_variant) ++
      newest_first(other_variant) ++ Enum.sort_by(unversioned, & &1.tag)
  end

  # Ties (`8.3` and `8.3.0` normalize alike) keep the more specific tag first, then the
  # newest build (`-ls301` before `-ls300`); tags equal in all of that (`1.0` and
  # `1.0-alpine`) fall back to alphabetical.
  defp newest_first(tags) do
    Enum.sort(tags, fn a, b ->
      case Version.compare(a.version, b.version) do
        :gt -> true
        :lt -> false
        :eq when a.precision != b.precision -> a.precision > b.precision
        :eq when a.build != b.build -> (a.build || -1) > (b.build || -1)
        :eq -> a.tag <= b.tag
      end
    end)
  end

  defp client, do: Application.get_env(:homelab, :registry_client, Distribution)
end
