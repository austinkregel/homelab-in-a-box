defmodule Homelab.SignInProvider do
  @moduledoc """
  The sign-in provider HIAB uses: an Authentik it installed, or an Authentik or aut.hair it
  was linked to. There is one at a time.

  At the provider HIAB has a client of its own, to sign people in to HIAB, and at Authentik a
  forward-auth provider that checks every app on SSO under the base domain. What it keeps
  about them is one encrypted setting, `auth_provider`, a JSON object with

    * `kind` - the `driver_id` of the `Homelab.Behaviours.SignInProvider`
    * `access` - what the driver needs to use its API
    * `version` - the provider's, when it says
    * `deployment_id` - its app, when HIAB installed it
    * `emails_verified` - whether HIAB's clients are told that addresses are verified
    * `client` - HIAB's own client, as the driver returned it, with as `named_issuer` the
      issuer its discovery document names when that is not its `issuer`
    * `mapping_made` - whether HIAB may delete its property mapping at Authentik
    * `forward_auth` - the `address` Traefik asks, and at Authentik the `domain` it covers
      and what was `made` there for it
    * `admin_password` - the first password of an Authentik HIAB installed, and as
      `installed_by` the browser it may be shown in, until the first sign-in

  HIAB signs in with the `oidc_*` settings, which `confirm/3` moves to the client, and
  Traefik asks the setting `forward_auth_address`. An operator can change both by hand, so
  `current/0` adds as `sign_in` what is so now: `"active"` when those settings are of the
  client, else `"pending"`, and then HIAB signs people in as it did before.
  """

  require Logger

  alias Homelab.{Accounts, Config, Deployments, Infrastructure, Repo, Settings}
  alias Homelab.Accounts.User
  alias Homelab.Auth.{KnownIssuer, OidcDiscovery}
  alias Homelab.Deployments.{Access, Deployment, SpecBuilder}
  alias Homelab.Networking.{Hostname, TlsProbe}
  alias Homelab.SignInProviders.{Authentik, Http, StandardRegistration}

  @setting "auth_provider"
  @unlinked "auth_provider_unlinked"
  @client_name "Homelab-in-a-box"
  @client_slug "homelab-hiab"

  @type t :: %{String.t() => term()}

  @typedoc """
  Why something was not done; `describe/2` makes a sentence of it. Besides the driver's
  problems:

    * `:linked` - there is a provider already
    * `:invalid_address` - the address is not an `https://` one
    * `{:blank, fields}` - what has to be filled in
    * `{:missing, rights, left_over}` - what the access may not do there
    * `{:not_there, what}` - a flow or key Authentik does not have
    * `:no_dns_token`, `:no_acme_email`, `:not_in_dns` - see `certificates/0`
    * `:invalid_email` - the address certificates are registered with is not one
  """
  @type reason ::
          :linked
          | :invalid_address
          | :no_dns_token
          | :no_acme_email
          | :not_in_dns
          | :invalid_email
          | {:blank, [String.t()]}
          | {:missing, [String.t()], [String.t()]}
          | {:not_there, String.t()}
          | Ecto.Changeset.t()
          | Homelab.Behaviours.SignInProvider.problem()

  # -- what there is --

  @doc "The provider HIAB uses, or nil."
  @spec current() :: t() | nil
  def current do
    if provider = read(@setting) do
      Map.put(
        provider,
        "sign_in",
        if(signs_in_with?(provider["client"]), do: "active", else: "pending")
      )
    end
  end

  # With its secret, for a client that was made anew can have the id of the one before.
  defp signs_in_with?(%{"issuer" => issuer, "client_id" => id, "client_secret" => secret}) do
    Settings.get("oidc_client_id") == id and Settings.get("oidc_client_secret") == secret and
      OidcDiscovery.same_issuer?(Settings.get("oidc_issuer"), issuer)
  end

  @doc "A provider that was unlinked while HIAB signs people in there, or nil."
  @spec unlinked() :: t() | nil
  def unlinked, do: read(@unlinked)

  defp read(key) do
    case Settings.get(key) do
      nil -> nil
      json -> Jason.decode!(json)
    end
  end

  @doc "The driver of the provider, by its record or its `driver_id`."
  @spec driver(t() | String.t()) :: module()
  def driver(%{"kind" => kind}), do: driver(kind)

  def driver(kind) do
    Enum.find(Config.sign_in_providers(), &(&1.driver_id() == kind)) ||
      raise ArgumentError, "#{inspect(kind)} is not a sign-in provider"
  end

  @doc "What the provider is called."
  @spec name(t() | String.t()) :: String.t()
  def name(provider), do: driver(provider).display_name()

  @doc "Whether HIAB signs people in at the provider."
  @spec active?(t() | nil) :: boolean()
  def active?(%{"sign_in" => "active"}), do: true
  def active?(_provider), do: false

  @doc "The client to confirm the sign-in with, while the provider waits for that."
  @spec pending() :: t() | nil
  def pending do
    case current() do
      %{"sign_in" => "pending"} = provider -> provider
      _ -> nil
    end
  end

  # -- SSO --

  @doc """
  Why an app at `hosts` can't be on SSO, as a sentence, or nil when it can. `app` is its
  deployment, when it has one.

  The one people sign in at can't: nobody could open it to sign in, and then neither HIAB
  nor an app on SSO. At Authentik one provider covers every app under the base domain, and
  it answers 404 for one that is elsewhere. Nothing is known about a forward auth address
  set by hand, so that is taken to cover everything.
  """
  @spec sso_refusal([String.t() | nil], Deployment.t() | nil) :: String.t() | nil
  def sso_refusal(hosts, app \\ nil) do
    address = Config.forward_auth_address()

    case current() do
      _provider when is_nil(address) ->
        "There is no sign-in provider. Install or link one in Settings, under Authentication."

      provider ->
        if signs_in_at?(provider, hosts, app),
          do:
            "People sign in at this app. Behind SSO nobody could open it to do that, so " <>
              "nobody could sign in to HIAB or to an app on SSO.",
          else: not_covered(provider, hosts, address)
    end
  end

  @doc "Whether people sign in at the app: to HIAB, or to the apps on SSO."
  @spec signs_in_at?(Deployment.t()) :: boolean()
  def signs_in_at?(app), do: signs_in_at?(current(), hosts(app), app)

  defp signs_in_at?(provider, hosts, app) do
    places =
      for address <- [
            Settings.get("oidc_issuer"),
            provider["access"]["address"],
            Config.forward_auth_address()
          ],
          is_binary(address),
          %URI{host: host} when is_binary(host) <- [URI.parse(address)],
          do: String.downcase(host)

    Enum.any?(places, &(&1 in hosts or &1 in names_in_docker(app))) or
      (app != nil and app.id != nil and app.id == provider["deployment_id"])
  end

  # What a forward auth address inside Docker calls it by.
  defp names_in_docker(%Deployment{id: id} = app) when not is_nil(id) do
    app = Repo.preload(app, [:tenant, :app_template])

    [
      SpecBuilder.service_name(app.tenant, app.app_template)
      | Access.effective_network_aliases(app)
    ]
  end

  defp names_in_docker(_new), do: []

  defp not_covered(
         %{"forward_auth" => %{"address" => address, "domain" => domain}} = provider,
         hosts,
         address
       ) do
    case Enum.reject(hosts, &(&1 in [nil, ""] or under?(&1, domain))) do
      [] -> nil
      others -> "#{name(provider)} checks apps under #{domain}, not #{Enum.join(others, ", ")}."
    end
  end

  defp not_covered(_none_or_by_hand, _hosts, _address), do: nil

  defp under?(host, domain), do: host == domain or String.ends_with?(host, "." <> domain)

  @doc """
  Deploys every running app on SSO again, so that Traefik asks the provider there is now. An
  app keeps the address it was deployed with. Returns how many are being deployed, and the
  ones that could not be, each with the reason.
  """
  @spec redeploy_apps() :: {non_neg_integer(), [{Deployment.t(), term()}]}
  def redeploy_apps do
    results = for app <- running_apps(), do: {app, redeploy(app)}
    refused = for {app, {:error, reason}} <- results, do: {app, reason}

    for {app, reason} <- refused,
        do: Logger.error("SSO: deployment #{app.id} was not deployed again: #{inspect(reason)}")

    {length(results) - length(refused), refused}
  end

  @doc "The apps on SSO that have a container."
  @spec running_apps() :: [Deployment.t()]
  def running_apps, do: Enum.filter(Deployments.list_on_sso(), &is_binary(&1.external_id))

  @doc """
  What a provider of `kind` would find: the `apps` on SSO that run, and the addresses among
  theirs that it does not check (`outside`).
  """
  @spec on_sso(String.t()) :: %{apps: [Deployment.t()], outside: [String.t()]}
  def on_sso(kind) do
    apps = running_apps()
    domain = Config.base_domain()

    outside =
      if driver(kind) == Authentik,
        do: for(app <- apps, host <- hosts(app), not under?(host, domain), do: host),
        else: []

    %{apps: apps, outside: outside}
  end

  @doc """
  What stops working with `domain` as the base domain, as a sentence, or nil. Authentik
  checks the apps under the one there was when it was linked.
  """
  @spec base_domain_warning(String.t()) :: String.t() | nil
  def base_domain_warning(domain) do
    with %{"forward_auth" => %{"domain" => covered}} = provider <- current(),
         true <- Hostname.normalize(domain) != covered do
      name = name(provider)

      "#{name} checks the apps on SSO under #{covered} only. An app at an address under " <>
        "another base domain can't be on SSO. Unlink #{name} before you change the domain, " <>
        "and link it again after that."
    else
      _covered_or_none -> nil
    end
  end

  defp hosts(%Deployment{domain: domain, additional_domains: others}),
    do: [domain | for(%{"host" => host} <- others || [], do: host)]

  # The routes of an app in another's network namespace are on that one's container.
  defp redeploy(%Deployment{network_parent_id: nil} = app),
    do: Deployments.reconverge_release(app)

  defp redeploy(app),
    do: Deployments.redeploy_netns_stack(app, plan: %{"kind" => "reconfigure"})

  # -- linking --

  @doc """
  Asks the provider at `attrs["address"]` what the access may do there. Returns the access as
  `link/2` takes it, with the first flows and key for the ones left out.
  """
  @spec check(String.t(), map()) :: {:ok, map(), map()} | {:error, reason()}
  def check(kind, attrs) do
    driver = driver(kind)

    guarded(fn ->
      with {:ok, access} <- access(driver, attrs),
           {:ok, report} <- driver.check(access),
           :ok <- may_all(report),
           {:ok, access} <- choose(driver, access, attrs, report),
           do: {:ok, access, report}
    end)
  end

  # Whatever a provider answers, what was made there before has to be deleted again, and the
  # exception about it may have the token in it, so only its kind and place are told.
  defp guarded(fun) do
    fun.()
  rescue
    error ->
      kind = inspect(error.__struct__)
      Logger.error("Sign-in provider: #{kind}\n#{places(__STACKTRACE__)}")
      {:error, {:unexpected, "HIAB stopped with #{kind}, and its log has the place"}}
  end

  defp places(stacktrace) do
    stacktrace
    |> Enum.map(fn
      {module, fun, args, at} when is_list(args) -> {module, fun, length(args), at}
      entry -> entry
    end)
    |> Exception.format_stacktrace()
  end

  defp access(driver, attrs) do
    fields = ["address" | secrets(driver)]
    attrs = Map.new(fields, &{&1, attrs |> Map.get(&1, "") |> to_string() |> String.trim()})

    case for({field, ""} <- attrs, do: field) do
      [] ->
        with {:ok, address} <- address(attrs["address"]),
             do: {:ok, %{attrs | "address" => address}}

      blank ->
        {:error, {:blank, blank}}
    end
  end

  defp secrets(Authentik), do: ["token"]
  defp secrets(StandardRegistration), do: ["client_id", "client_secret"]

  defp address(text) do
    case URI.new(String.trim_trailing(text, "/")) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil} = uri}
      when is_binary(host) and host != "" ->
        # As the provider writes it in what it says about itself.
        {:ok, URI.to_string(%{uri | host: String.downcase(host)})}

      _ ->
        {:error, :invalid_address}
    end
  end

  defp may_all(%{missing: []}), do: :ok
  defp may_all(%{missing: missing, left_over: left}), do: {:error, {:missing, missing, left}}

  defp choose(Authentik, access, attrs, %{flows: {sign_in, sign_out}, keys: keys}) do
    Enum.reduce_while(
      [
        {"authorization_flow", sign_in, "sign-in flow"},
        {"invalidation_flow", sign_out, "sign-out flow"},
        {"signing_key", keys, "signing key"}
      ],
      {:ok, access},
      fn {field, choices, what}, {:ok, access} ->
        ids = Enum.map(choices, fn {_name, id} -> id end)
        wanted = attrs[field] || List.first(ids)

        if wanted in ids and not is_nil(wanted),
          do: {:cont, {:ok, Map.put(access, field, wanted)}},
          else: {:halt, {:error, {:not_there, what}}}
      end
    )
  end

  defp choose(_driver, access, _attrs, _report), do: {:ok, access}

  @doc """
  Whether the provider still has the client HIAB signs people in with now, from before it was
  unlinked. `link/2` goes on with it then, so that sign-in stays where it is. `access` is what
  `check/2` returned.
  """
  @spec signs_in_there?(String.t(), map()) :: boolean()
  def signs_in_there?(kind, %{"address" => address} = access) do
    driver = driver(kind)

    with %{"kind" => ^kind, "address" => ^address, "client" => client} <- unlinked(),
         true <- signs_in_with?(client) do
      match?(
        {:ok, _client},
        guarded(fn -> driver.read_client(marked(driver, access), client) end)
      )
    else
      _another_or_none -> false
    end
  end

  @doc """
  Links the provider: makes HIAB's client there, and has Traefik ask it about the apps on
  SSO. When a step fails, what the steps before it made is deleted again.

  HIAB goes on signing people in as it does until `confirm/3`. The apps on SSO are for the
  caller to deploy again (`redeploy_apps/0`).
  """
  @spec link(String.t(), map()) :: {:ok, t()} | {:error, reason()}
  def link(kind, attrs), do: alone(fn -> make_link(kind, attrs) end)

  @doc """
  Runs `fun` while nobody else changes which provider there is. Who does looks first which
  one that is and may ask a provider in between, so two at once would both find none.
  """
  @spec alone((-> result)) :: result when result: var
  def alone(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])

  defp make_link(kind, attrs) do
    driver = driver(kind)

    with nil <- current(),
         {:ok, access, report} <- check(kind, attrs),
         {:ok, _draft} <-
           make_all(%{
             driver: driver,
             undo: [],
             record: %{
               "kind" => kind,
               "access" => marked(driver, access),
               "version" => report.version,
               "emails_verified" => report.emails_verified?
             }
           }) do
      {:ok, current()}
    else
      %{} -> {:error, :linked}
      {:error, reason} -> {:error, reason}
    end
  end

  # The one from before, when HIAB may still have things there with it.
  defp marked(Authentik, %{"address" => address} = access) do
    mark =
      case unlinked() do
        %{"kind" => "authentik", "address" => ^address, "mark" => mark} -> mark
        _none_or_another -> Authentik.mark()
      end

    Map.put(access, "mark", mark)
  end

  defp marked(_driver, access), do: access

  # Everything a link needs, or nothing.
  defp make_all(draft) do
    Enum.reduce_while(
      [
        &add_mapping/1,
        &add_client/1,
        &add_named_issuer/1,
        &add_forward_auth/1,
        &close_check/1,
        &save/1
      ],
      {:ok, draft},
      fn step, {:ok, draft} -> take(step, draft) end
    )
  end

  defp take(step, draft) do
    case guarded(fn -> step.(draft) end) do
      {:ok, draft} -> {:cont, {:ok, draft}}
      {:error, problem} -> {:halt, {:error, undo(draft, problem)}}
    end
  end

  defp add_mapping(%{driver: Authentik, record: record} = draft) do
    access = record["access"]

    with {:ok, pk, made_now?} <- Authentik.ensure_email_mapping(access) do
      draft =
        draft
        |> put_in([:record, "access", "email_mapping"], pk)
        |> put_in([:record, "mapping_made"], true)

      delete = fn -> Authentik.delete_email_mapping(access, pk) end

      {:ok,
       if(made_now?,
         do: undoable(draft, "the property mapping for email", delete),
         else: draft
       )}
    end
  end

  defp add_mapping(draft), do: {:ok, draft}

  defp add_client(%{driver: driver, record: %{"access" => access} = record} = draft) do
    spec = client_spec(record["emails_verified"])

    with :gone <- keep_client(driver, record, spec),
         {:ok, client} <- driver.create_client(access, spec) do
      {:ok,
       draft
       |> put_in([:record, "client"], client)
       |> undoable("the client #{client["client_id"]}", fn ->
         driver.delete_client(access, client)
       end)}
    else
      {:kept, client} -> take_up(draft, client)
      {:error, problem} -> {:error, problem}
    end
  end

  # HIAB signs people in with it all the while, unless an operator changed that by hand.
  defp take_up(draft, client) do
    with :ok <- if(signs_in_with?(unlinked()["client"]), do: save_secret(client), else: :ok),
         do: {:ok, put_in(draft.record["client"], client)}
  end

  defp save_secret(client), do: Settings.put_all([secret_setting(client)])

  # A provider that was unlinked while HIAB signs people in there has HIAB's client still,
  # unless it was set up again and has somebody else's in that place.
  defp keep_client(driver, %{"kind" => kind, "access" => %{"address" => address} = access}, spec) do
    with %{"kind" => ^kind, "address" => ^address, "client" => client} <- unlinked(),
         {:ok, client} <- driver.change_client(access, client, spec) do
      {:kept, client}
    else
      {:error, {:refused, status, _}} when status in [401, 404] -> :gone
      {:error, {:not_ours, _name}} -> :gone
      {:error, problem} -> {:error, problem}
      _none_or_another -> :gone
    end
  end

  defp add_named_issuer(%{record: %{"client" => client}} = draft) do
    with {:ok, client} <- name_issuer(client), do: {:ok, put_in(draft.record["client"], client)}
  end

  defp add_forward_auth(%{driver: driver, record: %{"access" => access}} = draft) do
    with {:ok, forward_auth} <- make_forward_auth(driver, access) do
      record = Map.put(draft.record, "forward_auth", forward_auth)

      {:ok,
       undoable(%{draft | record: record}, "the provider for forward auth", fn ->
         remove_forward_auth(record)
       end)}
    end
  end

  defp close_check(%{record: record} = draft) do
    with :ok <- keep_check_private(record),
         do:
           {:ok,
            undoable(draft, "the route that keeps its check private", fn -> open_check(record) end)}
  end

  defp save(%{record: record} = draft) do
    with :ok <- use_provider(record), do: {:ok, draft}
  end

  defp undoable(draft, what, undo), do: %{draft | undo: [{what, undo} | draft.undo]}

  # The newest first: the client is told of the mapping.
  defp undo(%{undo: undo}, problem) do
    case for({what, undo} <- undo, guarded(undo) != :ok, do: what) do
      [] -> problem
      left_over -> {:left_over, left_over, problem}
    end
  end

  # -- the parts, which an install makes one by one --

  @doc "HIAB's own client as it has to be at the provider."
  @spec client_spec(boolean()) :: Homelab.Behaviours.SignInProvider.spec()
  def client_spec(verified_emails?) do
    %{
      name: @client_name,
      slug: @client_slug,
      redirect_uris: [redirect_uri()],
      post_logout_redirect_uris: [],
      verified_emails?: verified_emails?
    }
  end

  @doc """
  Reads which issuer the client's discovery document names, and returns the client with it.
  An Authentik with one issuer for all its providers names its own address.
  """
  @spec name_issuer(Homelab.Behaviours.SignInProvider.client()) ::
          {:ok, Homelab.Behaviours.SignInProvider.client()} | {:error, Http.problem()}
  def name_issuer(%{"issuer" => issuer} = client) do
    with {:ok, %{issuer: named}} <- OidcDiscovery.discover(issuer) do
      if OidcDiscovery.same_issuer?(named, issuer),
        do: {:ok, Map.delete(client, "named_issuer")},
        else: {:ok, Map.put(client, "named_issuer", named)}
    end
  end

  @doc "The issuer the discovery document of HIAB's client has to name."
  @spec named_issuer(Homelab.Behaviours.SignInProvider.client()) :: String.t()
  def named_issuer(%{"named_issuer" => named}), do: named
  def named_issuer(%{"issuer" => issuer}), do: issuer

  @doc "The address a sign-in to HIAB comes back to."
  @spec redirect_uri() :: String.t()
  def redirect_uri, do: HomelabWeb.Endpoint.url() <> "/auth/oidc/callback"

  @doc "Where somebody signs in to confirm that it works."
  @spec confirm_path() :: String.t()
  def confirm_path, do: "/auth/oidc/confirm"

  @doc """
  Makes what the driver needs at the provider to check the apps on SSO, and returns it with
  the address Traefik is to ask.
  """
  @spec make_forward_auth(module(), map()) ::
          {:ok, map()} | {:error, Homelab.Behaviours.SignInProvider.problem()}
  def make_forward_auth(Authentik, %{"address" => address} = access) do
    domain = Config.base_domain()

    with {:ok, made} <-
           Authentik.add_forward_auth(access, %{external_host: address, cookie_domain: domain}) do
      {:ok, %{"address" => asked_at(Authentik, address), "domain" => domain, "made" => made}}
    end
  end

  def make_forward_auth(driver, %{"address" => address}),
    do: {:ok, %{"address" => asked_at(driver, address)}}

  # An app of this HIAB is asked inside Docker, where its certificate and DNS don't matter.
  defp asked_at(driver, address) do
    server =
      case app_at(address) do
        nil -> address
        app -> "http://#{SpecBuilder.service_name(app.tenant, app.app_template)}:#{driver.port()}"
      end

    driver.forward_auth_address(server)
  end

  defp app_at(address) do
    app = Deployments.get_deployment_by_hostname(URI.parse(address).host)
    if app && is_nil(app.network_parent_id) && Access.proxy_mode?(app), do: app
  end

  @doc "Deletes what `make_forward_auth/2` made at the provider."
  @spec remove_forward_auth(t()) :: :ok | {:error, Homelab.Behaviours.SignInProvider.problem()}
  def remove_forward_auth(%{"forward_auth" => %{"made" => made}, "access" => access}),
    do: Authentik.remove_forward_auth(access, made)

  def remove_forward_auth(_provider), do: :ok

  @doc """
  How many policies, groups and people somebody bound at Authentik to what checks the apps
  on SSO. Unlinking deletes them with it. `{:ok, 0}` at aut.hair, which has nothing of the
  kind, and an error when Authentik doesn't say, such as to a token that may not see it.
  """
  @spec bindings(t()) ::
          {:ok, non_neg_integer()} | {:error, Homelab.Behaviours.SignInProvider.problem()}
  def bindings(%{"forward_auth" => %{"made" => made}, "access" => access}),
    do: Authentik.bindings(access, made)

  def bindings(_provider), do: {:ok, 0}

  @doc """
  Keeps the path Traefik asks at aut.hair off every public address of it, when it is an app
  of this HIAB: it is only for Traefik, and aut.hair does not tell who is asking. At another
  host that is for whoever runs it. Authentik's has to be public, for people sign in
  through it.
  """
  @spec keep_check_private(t() | nil) :: :ok | {:error, term()}
  def keep_check_private(%{"kind" => "aut_hair", "access" => %{"address" => address}}),
    do: if(app = app_at(address), do: refuse_path(hosts(app)), else: :ok)

  def keep_check_private(_provider), do: :ok

  defp refuse_path(hosts) do
    with {:error, reason} <- Infrastructure.ensure_forward_auth_path(hosts),
         do: {:error, {:proxy, reason}}
  end

  @doc "Has HIAB use the provider from now on. For a caller that is `alone/1`."
  @spec use_provider(t()) :: :ok | {:error, Ecto.Changeset.t()}
  def use_provider(%{"client" => client} = record) do
    known = if signs_in_with?(client), do: [issuer_setting(client)], else: []

    Settings.put_all([
      setting(@setting, record),
      {"forward_auth_address", record["forward_auth"]["address"], category: "auth"},
      {:delete, @unlinked} | known
    ])
  end

  defp issuer_setting(client), do: KnownIssuer.change(client["issuer"], named_issuer(client))

  # The provider may have given the client another secret, and HIAB has to sign in with that
  # one when it signs in with the client.
  defp update(%{"client" => client} = changes) do
    provider = current()
    secret = if active?(provider), do: [secret_setting(client)], else: []
    Settings.put_all([setting(@setting, Map.merge(provider, changes)) | secret])
  end

  defp setting(key, record) do
    {key, record |> Map.delete("sign_in") |> Jason.encode!(), encrypt: true, category: "auth"}
  end

  defp secret_setting(client),
    do: {"oidc_client_secret", client["client_secret"], encrypt: true, category: "auth"}

  # -- signing in to HIAB there --

  @doc """
  Whether HIAB has certificates, for a browser comes back from the provider to an `https://`
  address. `:there` when the base domain serves one that browsers trust, which takes a TLS
  handshake to find out, `:coming` when HIAB has what it needs to get one, or what it lacks:

    * `:no_dns_token` - a Cloudflare token, without which there is no Traefik either
    * `:no_acme_email` - the address they are registered with
    * `:not_in_dns` - the base domain does not resolve
  """
  @spec certificates() ::
          {:ok, :there | :coming} | {:error, :no_dns_token | :no_acme_email | :not_in_dns}
  def certificates do
    cond do
      trusted?(Config.fetch_base_domain()) -> {:ok, :there}
      is_nil(Infrastructure.dns_token_source()) -> {:error, :no_dns_token}
      is_nil(Infrastructure.acme_email()) -> {:error, :no_acme_email}
      not Infrastructure.acme_ready?() -> {:error, :not_in_dns}
      true -> {:ok, :coming}
    end
  end

  # Not `Infrastructure.tls_enforced?/0`, which stays true when the base domain changes, and
  # becomes true hours after the certificate is there.
  defp trusted?({:error, :base_domain_unconfigured}), do: false

  defp trusted?({:ok, domain}) do
    probe = Application.get_env(:homelab, :tls_probe, TlsProbe)

    match?(
      {:ok, %{status: status}} when status in [:valid, :expiring],
      probe.inspect_domain(domain)
    )
  end

  @doc """
  Moves HIAB's sign-in to the provider, for the person that just signed in there with
  `client`: `userinfo` is what it says about them, and `user` who they are in HIAB, or nil
  while it has no people. Returns the user they are from now on. See
  `Homelab.Accounts.move_to_provider/3` for who that is, and when it is refused.

  It is `:not_pending` when the provider with that client no longer waits for it: another
  was linked, or somebody else confirmed it, while the provider was asked who signed in.
  """
  @spec confirm(map(), User.t() | nil, Homelab.Behaviours.SignInProvider.client()) ::
          {:ok, User.t()} | {:error, term()}
  def confirm(userinfo, user, %{"issuer" => issuer, "client_id" => id}) do
    alone(fn ->
      case pending() do
        %{"client" => %{"issuer" => ^issuer, "client_id" => ^id}} = provider ->
          move(provider, userinfo, user)

        _none_or_another ->
          {:error, :not_pending}
      end
    end)
  end

  defp move(%{"client" => client} = provider, userinfo, user) do
    same_issuer? = OidcDiscovery.same_issuer?(Settings.get("oidc_issuer"), client["issuer"])

    Repo.transact(fn ->
      with {:ok, user} <- Accounts.move_to_provider(userinfo, user, same_issuer?),
           :ok <-
             Settings.put_all([
               {"oidc_issuer", client["issuer"], category: "auth"},
               {"oidc_client_id", client["client_id"], category: "auth"},
               secret_setting(client),
               issuer_setting(client),
               setting(@setting, Map.drop(provider, ["admin_password", "installed_by"]))
             ]),
           do: {:ok, user}
    end)
  end

  @doc """
  Whether the email address somebody signs in with is theirs as far as the provider can
  tell, asked now: HIAB's clients at Authentik are told that addresses are verified, which
  stops being so when people are allowed to change their own.
  """
  @spec vouches_for_emails?() :: boolean()
  def vouches_for_emails? do
    case current() do
      nil ->
        true

      provider ->
        match?({:ok, %{emails_verified?: true}}, driver(provider).status(provider["access"]))
    end
  end

  # -- looking after it --

  @doc """
  Asks the provider whether it answers and still has HIAB's client, and keeps its version
  and the client's secret. When people were allowed to change their own address there, or no
  longer are, the client is changed to say so.
  """
  @spec refresh() :: {:ok, t()} | {:error, reason()}
  def refresh, do: alone(fn -> guarded(fn -> refresh(current()) end) end)

  defp refresh(%{"access" => access} = provider) do
    with {:ok, %{version: version, emails_verified?: verified?}} <-
           driver(provider).status(access),
         {:ok, client} <- client_now(provider, verified?),
         said = %{"version" => version, "emails_verified" => verified?, "client" => client},
         :ok <- if(Map.take(provider, Map.keys(said)) == said, do: :ok, else: update(said)),
         do: {:ok, current()}
  end

  # As it is at the provider, told whether addresses are verified.
  defp client_now(%{"access" => access, "client" => client} = provider, verified?) do
    if verified? == provider["emails_verified"],
      do: driver(provider).read_client(access, client),
      else: driver(provider).change_client(access, client, client_spec(verified?))
  end

  @doc "Whether HIAB's client may send people back to the address HIAB has now."
  @spec redirect_registered?(t()) :: boolean()
  def redirect_registered?(%{"client" => client}), do: redirect_uri() in client["redirect_uris"]

  @doc "Registers the address HIAB has now at the provider, in place of the one before."
  @spec register_redirect() :: :ok | {:error, reason()}
  def register_redirect, do: alone(&change_redirect/0)

  defp change_redirect do
    %{"access" => access, "client" => client} = provider = current()
    spec = client_spec(provider["emails_verified"])

    guarded(fn ->
      with {:ok, client} <- driver(provider).change_client(access, client, spec),
           do: update(%{"client" => client})
    end)
  end

  @doc """
  The password of the admin of an Authentik HIAB installed, until somebody has signed in
  there.
  """
  @spec admin_password(t()) :: String.t() | nil
  def admin_password(provider), do: provider["admin_password"]

  @doc """
  Whether that password may be shown to `user`, who is an administrator, or in `browser`,
  which is the one the install was started in (`browser_hash/1`).
  """
  @spec shows_admin_password?(t(), User.t() | nil, String.t() | nil) :: boolean()
  def shows_admin_password?(provider, user, browser) do
    by = provider["installed_by"]

    Accounts.admin?(user) or
      (is_binary(by) and is_binary(browser) and browser_hash(browser) == by)
  end

  @doc "What is kept of the id of a browser session."
  @spec browser_hash(String.t()) :: String.t()
  def browser_hash(browser), do: :sha256 |> :crypto.hash(browser) |> Base.encode16(case: :lower)

  @doc """
  Stops using the provider, which goes on running. Its forward auth is removed, and so is a
  client nobody has signed in with yet. While HIAB signs people in there it goes on doing
  so, with the client it has.

  `leave: true` removes nothing at the provider, for one that is gone or refuses.
  """
  @spec unlink(keyword()) :: :ok | {:error, reason()}
  def unlink(opts \\ []), do: alone(fn -> unlink(current(), opts) end)

  # Somebody else was first.
  defp unlink(nil, _opts), do: :ok

  defp unlink(provider, opts) do
    remove = if opts[:leave], do: fn -> :ok end, else: fn -> remove_made(provider) end

    with :ok <- guarded(remove),
         :ok <- open_check(provider),
         do: Settings.put_all([{:delete, @setting} | left_behind(provider)])
  end

  # An address set by hand since stays, and so does a client people sign in with.
  defp left_behind(%{"forward_auth" => %{"address" => address}} = provider) do
    asked = if Config.forward_auth_address() == address, do: [{:delete, "forward_auth_address"}]
    used = if active?(provider), do: [setting(@unlinked, kept(provider))]
    List.wrap(asked) ++ List.wrap(used)
  end

  defp remove_made(%{"access" => access} = provider) do
    with :ok <- remove_forward_auth(provider),
         false <- active?(provider),
         :ok <- driver(provider).delete_client(access, provider["client"]) do
      if provider["mapping_made"],
        do: Authentik.delete_email_mapping(access, access["email_mapping"]),
        else: :ok
    else
      true -> :ok
      {:error, problem} -> {:error, problem}
    end
  end

  defp open_check(%{"kind" => "aut_hair", "access" => %{"address" => address}}),
    do: if(app_at(address), do: refuse_path([]), else: :ok)

  defp open_check(_provider), do: :ok

  defp kept(%{"access" => access} = provider) do
    provider
    |> Map.take(["kind", "client"])
    |> Map.merge(Map.take(access, ["address", "mark"]))
  end

  # -- words --

  @doc "Why something was not done at the provider called `name`, as a sentence."
  @spec describe(reason() | term(), String.t()) :: String.t()
  def describe(:linked, _name), do: "HIAB has a sign-in provider already. Unlink it first."

  def describe(:invalid_address, _name),
    do: "The address has to be an https:// one, such as https://auth.example.com."

  def describe(:no_dns_token, _name) do
    "HIAB has no Cloudflare token, so it can't get a certificate. Set TRAEFIK_DNS_API_TOKEN " <>
      "in .env and start HIAB again. Once setup is finished, you can also enter it in " <>
      "Settings, under DNS & Domains."
  end

  def describe(:no_acme_email, _name) do
    "HIAB can't get a certificate before it has an email address to register with. Enter the " <>
      "ACME email in Settings, under DNS & Domains."
  end

  def describe(:not_in_dns, _name) do
    "HIAB can't get a certificate yet: #{Config.base_domain()} is not in DNS. Add it there, " <>
      "then try again."
  end

  def describe(:invalid_email, _name),
    do: "Enter one email address for certificates, such as you@example.com."

  def describe({:blank, fields}, _name),
    do: "Fill in the #{Enum.map_join(fields, ", ", &label/1)}."

  def describe({:missing, missing, left_over}, name) do
    said = "#{name} does not let this access #{Enum.join(missing, ", ")}."

    if left_over == [],
      do: said,
      else:
        said <>
          " HIAB could not delete what it made there to find out: #{Enum.join(left_over, ", ")}."
  end

  def describe({:not_there, what}, name), do: "#{name} does not have that #{what}."
  def describe(%Ecto.Changeset{} = changeset, _name), do: Settings.describe_refusal(changeset)

  def describe({:proxy, reason}, _name),
    do: "Traefik did not take the route that keeps the check private: #{inspect(reason)}."

  def describe({:left_over, names, problem}, name) do
    "#{describe(problem, name)} HIAB could not delete what it had made there by then: " <>
      "#{Enum.join(names, ", ")}."
  end

  def describe(problem, name), do: Http.describe(problem, name)

  defp label("address"), do: "address"
  defp label("token"), do: "API token"
  defp label("client_id"), do: "client ID"
  defp label("client_secret"), do: "client secret"
end
