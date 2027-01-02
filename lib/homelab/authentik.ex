defmodule Homelab.Authentik do
  @moduledoc """
  Installs Authentik as HIAB's sign-in provider: the apps of `Homelab.Authentik.Roles`, as a
  `Homelab.CuratedStack`, which `Homelab.Authentik.SetUp` sets up in the same release.
  """

  alias Homelab.Authentik.Roles
  alias Homelab.{CuratedStack, SignInProvider}
  alias Homelab.Deployments.Release
  alias Homelab.Tenants.Tenant

  @typedoc """
    * `space` - the id of an existing space, or the attributes of one to create
    * `domain` - the address Authentik is opened at, under the base domain
    * `email` - the address of its first administrator
    * `browser` - the id of the browser session it is installed from, which is shown the
      first password though nobody is signed in
  """
  @type install_opts :: %{
          required(:space) => integer() | map(),
          required(:domain) => String.t(),
          required(:email) => String.t(),
          optional(:browser) => String.t() | nil
        }

  @doc """
  Installs Authentik. Besides what `Homelab.CuratedStack.install/2` refuses:

    * `:linked` - HIAB has a sign-in provider
    * `:installing` - an Authentik is being installed
    * what `Homelab.SignInProvider.certificates/0` returns when HIAB can't get one
  """
  @spec install(install_opts()) ::
          {:ok, %{space: Tenant.t(), release: Release.t()}} | {:error, term()}
  def install(opts) do
    cond do
      SignInProvider.current() ->
        {:error, :linked}

      installing() ->
        {:error, :installing}

      true ->
        with {:ok, _there_or_coming} <- SignInProvider.certificates(),
             do: start(Map.put(opts, :plan, plan(opts[:browser])))
    end
  end

  # Another install can have started since the question above, so the database lets only one
  # have a release at a time.
  defp start(opts) do
    case CuratedStack.install(Roles, opts) do
      {:error, %Ecto.Changeset{data: %Release{}, errors: [plan: _taken]}} ->
        {:error, :installing}

      result ->
        result
    end
  end

  defp plan(nil), do: %{}
  defp plan(browser), do: %{"installed_by" => SignInProvider.browser_hash(browser)}

  @doc "The release that installs Authentik now, or nil."
  @spec installing() :: Release.t() | nil
  def installing, do: CuratedStack.installing(Roles)

  @doc "Why the last install failed, or nil when there is an Authentik."
  @spec last_failure() :: String.t() | nil
  def last_failure do
    if SignInProvider.current() || CuratedStack.spaces(Roles) != [],
      do: nil,
      else: CuratedStack.last_failure(Roles)
  end
end
