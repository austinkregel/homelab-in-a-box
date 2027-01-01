defmodule Homelab.SignInProviders.Authentik do
  @moduledoc """
  Authentik's API, as HIAB uses it: what its token may do, the OpenID Connect clients, and
  the forward-auth provider that covers every app under the base domain.

  A client at Authentik is two objects, an OAuth2 provider and the application it belongs
  to. HIAB keeps the ids of both, and changes and deletes only those.

  The `access` has `"address"` and `"token"`, and for the clients HIAB makes the ids of the
  two flows (`"authorization_flow"`, `"invalidation_flow"`) and of the `"signing_key"`. With
  an `"email_mapping"` they are told that email addresses are verified; without one they get
  Authentik's own, which says they are not.
  """

  @behaviour Homelab.Behaviours.SignInProvider

  alias Homelab.Networking.AppAddress
  alias Homelab.SignInProviders.Http

  @email_mapping %{
    "name" => "HIAB: email, verified",
    "scope_name" => "email",
    "expression" => ~s|return {"email": request.user.email, "email_verified": True}|
  }

  @trial "HIAB access check"
  @trial_slug "homelab-hiab-check"

  # Authentik calls the token of its bootstrap variables this.
  @first_token "authentik-bootstrap-token"
  @account "hiab"
  @role "HIAB"
  @account_token "hiab-api"

  # What the account HIAB makes for itself may do. A property mapping is Python that
  # Authentik runs with access to its whole database, so the right to add or change one is
  # as good as being an administrator, and the account only gets to see them.
  @permissions for(
                 {app, model} <- [
                   {"authentik_providers_oauth2", "oauth2provider"},
                   {"authentik_providers_proxy", "proxyprovider"},
                   {"authentik_core", "application"}
                 ],
                 verb <- ~w(view add change delete),
                 do: "#{app}.#{verb}_#{model}"
               ) ++
                 ~w(
                   authentik_providers_oauth2.view_scopemapping
                   authentik_outposts.view_outpost
                   authentik_outposts.change_outpost
                   authentik_flows.view_flow
                   authentik_crypto.view_certificatekeypair
                   authentik_rbac.view_system_settings
                 )

  @oauth2 "/providers/oauth2/"
  @proxy "/providers/proxy/"
  @applications "/core/applications/"
  @mappings "/propertymappings/provider/scope/"

  @impl true
  def driver_id, do: "authentik"

  @impl true
  def display_name, do: "Authentik"

  @doc "The permissions of the account HIAB makes for itself."
  @spec permissions() :: [String.t()]
  def permissions, do: @permissions

  @doc "The port Authentik's server listens on."
  def port, do: 9000

  @doc """
  The address Traefik asks whether a request may pass, at the Authentik server Traefik
  reaches at `server`, such as `https://auth.example.com`.
  """
  @spec forward_auth_address(String.t()) :: String.t()
  def forward_auth_address(server), do: server <> "/outpost.goauthentik.io/auth/traefik"

  # -- what the token may do --

  @doc """
  What the token may do. The report also has the `flows` to sign in and out with and the
  signing `keys`, each as `{name, id}`, with the ones Authentik comes with first.

  Seeing and adding are answered without changing anything. Whether the token may change and
  delete only shows on an object, so the check makes one of each, called "#{@trial}", and
  deletes them.
  """
  @impl true
  def check(access) do
    with {:ok, _me} <- get(access, "/core/users/me/"),
         {:ok, views} <- look(access),
         do: report(access, views)
  end

  # A view is allowed or not; anything else means Authentik was not asked.
  defp look(access) do
    Enum.reduce_while(views(), {:ok, %{}}, fn {name, path, what}, {:ok, seen} ->
      result = get(access, path)

      case problem(result) do
        nil -> {:cont, {:ok, Map.put(seen, name, {what, result})}}
        problem -> {:halt, {:error, problem}}
      end
    end)
  end

  @impl true
  def status(access) do
    with {:ok, _} = settings <- get(access, "/admin/settings/"),
         do: {:ok, %{version: version(access), emails_verified?: verified?(settings)}}
  end

  # People can't change their own address, as far as the token can see.
  defp verified?({:ok, settings}), do: settings["default_user_change_email"] == false
  defp verified?({:error, _problem}), do: false

  defp views do
    [
      {:settings, "/admin/settings/", "see the system settings"},
      {:sign_in, "/flows/instances/?designation=authorization&page_size=200", "see flows"},
      {:sign_out, "/flows/instances/?designation=invalidation&page_size=200", "see flows"},
      {:keys, "/crypto/certificatekeypairs/?has_key=true&page_size=200", "see certificates"},
      {:mappings, @mappings <> "?page_size=200", "see property mappings"},
      {:outposts, embedded_outpost_path(), "see outposts"},
      {:oauth2, @oauth2 <> "?page_size=1", "see OAuth2 providers"},
      {:proxy, @proxy <> "?page_size=1", "see proxy providers"},
      {:applications, @applications <> "?page_size=1", "see applications"}
    ]
  end

  defp report(access, views) do
    unseen = for {_name, {what, {:error, _}}} <- views, do: what
    flows = {choices(views.sign_in), choices(views.sign_out)}
    keys = choices(views.keys)
    {_what, settings} = views.settings

    with {:ok, missing, left_over} <- trial(access, flows, keys, outpost(views.outposts)) do
      {:ok,
       %{
         version: version(access),
         flows: flows,
         keys: keys,
         emails_verified?: verified?(settings),
         missing: Enum.uniq(unseen ++ missing),
         left_over: left_over
       }}
    end
  end

  # For the page only, so a token that may not see it is no problem.
  defp version(access) do
    case get(access, "/admin/version/") do
      {:ok, %{"version_current" => version}} -> version
      _ -> nil
    end
  end

  @defaults [
    "default-provider-authorization-implicit-consent",
    "default-provider-invalidation-flow",
    "authentik Self-signed Certificate"
  ]

  defp choices({_what, {:ok, %{"results" => results}}}) do
    results
    |> Enum.map(&{&1["slug"] || &1["name"], &1["pk"]})
    |> Enum.sort_by(fn {name, _id} -> {name not in @defaults, name} end)
  end

  defp choices(_unseen), do: []

  defp outpost({_what, {:ok, %{"results" => [outpost | _]}}}), do: outpost
  defp outpost(_unseen), do: nil

  # A right shows by a 403. Without the right to add an object, whether it may be changed and
  # deleted can't be told.
  defp trial(access, {sign_in, sign_out}, keys, outpost) do
    flows = %{"authorization_flow" => id(sign_in), "invalidation_flow" => id(sign_out)}

    kinds = [
      {"property mappings", @mappings, %{@email_mapping | "name" => @trial}, [:add, :delete]},
      {"OAuth2 providers", @oauth2,
       Map.merge(flows, %{
         "name" => @trial,
         "client_id" => @trial_slug,
         "client_type" => "confidential",
         "redirect_uris" => [],
         "signing_key" => id(keys)
       }), [:add, :change, :delete]},
      {"proxy providers", @proxy,
       Map.merge(flows, %{
         "name" => @trial <> ", forward auth",
         "mode" => "forward_single",
         "external_host" => "https://hiab-access-check.invalid"
       }), [:add, :change, :delete]},
      {"applications", @applications, %{"name" => @trial, "slug" => @trial_slug},
       [:add, :change, :delete]}
    ]

    tried =
      kinds
      |> Enum.reduce_while([try_outpost(access, outpost)], fn {what, path, attrs, rights},
                                                              tried ->
        if hd(tried).problem,
          do: {:halt, tried},
          else: {:cont, [try_kind(access, what, path, attrs, rights) | tried]}
      end)
      |> Enum.reverse()

    missing = Enum.flat_map(tried, & &1.missing)
    left_over = Enum.flat_map(tried, & &1.left_over)

    case {List.last(tried).problem, left_over} do
      {nil, _} -> {:ok, missing, left_over}
      {problem, []} -> {:error, problem}
      {problem, left_over} -> {:error, {:left_over, left_over, problem}}
    end
  end

  defp id([{_name, id} | _]), do: id
  defp id([]), do: nil

  @nothing_missing %{missing: [], left_over: [], problem: nil}

  defp try_kind(access, what, path, attrs, rights) do
    case make_trial(access, path, attrs) do
      {:ok, made} ->
        try_object(access, what, at(path, made), attrs, rights)

      {:error, problem} ->
        if refused_for_flows?(problem, attrs),
          do: @nothing_missing,
          else: not_made(access, what, path, attrs["name"], problem)
    end
  end

  defp try_object(access, what, object, attrs, rights) do
    # A proxy provider is checked as one in the mode "proxy" unless a change names its own.
    same = Map.take(attrs, ["name", "mode"])
    changed = if :change in rights, do: patch(access, object, same), else: :ok
    deleted = delete(access, object)

    %{
      missing: refusals([{"change #{what}", changed}, {"delete #{what}", deleted}]),
      left_over: if(deleted == :ok, do: [], else: [attrs["name"]]),
      problem: problem(changed) || problem(deleted)
    }
  end

  # Without its flows a provider is refused once the right to add one is there, and that the
  # token can't see the flows is reported already.
  defp refused_for_flows?({:refused, 400, _}, %{} = attrs) do
    Enum.any?(
      ["authorization_flow", "invalidation_flow"],
      &(is_map_key(attrs, &1) and is_nil(attrs[&1]))
    )
  end

  defp refused_for_flows?(_problem, _attrs), do: false

  defp not_made(access, what, path, name, problem) do
    gone? = not Http.answer_lost?(problem) or delete_named(access, path, name) == :ok

    %{
      missing: refusals([{"create #{what}", {:error, problem}}]),
      left_over: if(gone?, do: [], else: [name]),
      problem: problem({:error, problem})
    }
  end

  # An earlier check may have left its object behind, for want of the right to delete it.
  defp make_trial(access, path, attrs) do
    with {:error, {:refused, 400, _}} = refused <- post(access, path, attrs) do
      case named(access, path, attrs["name"]) do
        {:ok, [found | _]} -> {:ok, found}
        _none -> refused
      end
    end
  end

  # The list of providers has to be a list, so this changes nothing: 400 with the right to
  # change the outpost, 403 without.
  defp try_outpost(_access, nil), do: @nothing_missing

  defp try_outpost(access, %{"pk" => pk}) do
    changed =
      with {:error, {:refused, 400, _}} <-
             patch(access, outpost_path(pk), %{"providers" => "-"}),
           do: :ok

    %{
      missing: refusals([{"change outposts", changed}]),
      left_over: [],
      problem: problem(changed)
    }
  end

  defp refusals(results), do: for({what, {:error, {:refused, 403, _}}} <- results, do: what)

  defp problem({:error, {:refused, 403, _}}), do: nil
  defp problem({:error, problem}), do: problem
  defp problem(_done), do: nil

  # -- the mapping --

  @doc """
  The id of the mapping that tells apps an email address is verified, made when Authentik
  does not have it, and whether it was made now.
  """
  @spec ensure_email_mapping(map()) :: {:ok, String.t(), boolean()} | {:error, Http.problem()}
  def ensure_email_mapping(access) do
    with {:ok, found} <- named(access, @mappings, @email_mapping["name"]) do
      case Enum.find(found, &(Map.take(&1, Map.keys(@email_mapping)) == @email_mapping)) do
        %{"pk" => pk} ->
          {:ok, pk, false}

        nil ->
          make_email_mapping(access)
      end
    end
  end

  defp make_email_mapping(access) do
    name = @email_mapping["name"]

    case post(access, @mappings, @email_mapping) do
      {:ok, %{"pk" => pk}} ->
        {:ok, pk, true}

      {:error, problem} ->
        if Http.answer_lost?(problem),
          do: undo(problem, name, delete_named(access, @mappings, name)),
          else: {:error, problem}
    end
  end

  @doc "Deletes a mapping HIAB made."
  @spec delete_email_mapping(map(), String.t()) :: :ok | {:error, Http.problem()}
  def delete_email_mapping(access, pk), do: delete(access, @mappings <> "#{pk}/")

  # The mappings every client gets: who it is, and the email as HIAB or Authentik words it.
  defp mappings(access, verified?) do
    with {:ok, %{"results" => all}} <- get(access, @mappings <> "?page_size=200") do
      managed = Map.new(all, &{&1["managed"], &1["pk"]})
      scope = fn name -> managed["goauthentik.io/providers/oauth2/scope-#{name}"] end
      email = if verified?, do: access["email_mapping"], else: scope.("email")
      all_there(openid: scope.("openid"), profile: scope.("profile"), email: email)
    end
  end

  defp all_there(mappings) do
    case for({name, nil} <- mappings, do: name) do
      [] -> {:ok, Keyword.values(mappings)}
      names -> {:error, {:unexpected, "it has no mapping for #{Enum.join(names, ", ")}"}}
    end
  end

  # -- clients --

  @impl true
  def create_client(access, spec) do
    name = &"#{spec.name} (#{&1})"

    with {:ok, mappings} <- mappings(access, spec.verified_emails?),
         {:ok, slug} <- free_slug(access, spec.slug, @oauth2, name) do
      provider =
        access
        |> Map.take(["authorization_flow", "invalidation_flow", "signing_key"])
        |> Map.merge(%{
          "name" => name.(slug),
          "client_type" => "confidential",
          "client_id" => slug,
          "grant_types" => ["authorization_code"],
          "redirect_uris" => redirect_uris(spec),
          "property_mappings" => mappings
        })

      with {:ok, made} <- create_application(access, @oauth2, provider, spec.name, slug) do
        {:ok,
         %{
           "provider" => made["pk"],
           "application" => slug,
           "client_id" => made["client_id"],
           "client_secret" => made["client_secret"],
           "issuer" => "#{access["address"]}/application/o/#{slug}/",
           "redirect_uris" => spec.redirect_uris
         }}
      end
    end
  end

  @impl true
  def change_client(access, client, spec) do
    with {:ok, mappings} <- mappings(access, spec.verified_emails?),
         {:ok, _changed} <-
           patch(access, @oauth2 <> "#{client["provider"]}/", %{
             "redirect_uris" => redirect_uris(spec),
             "property_mappings" => mappings
           }) do
      {:ok, %{client | "redirect_uris" => spec.redirect_uris}}
    end
  end

  @impl true
  def delete_client(access, client), do: delete_application(access, @oauth2, client)

  defp redirect_uris(spec) do
    Enum.map(spec.redirect_uris, &%{"matching_mode" => "strict", "url" => &1}) ++
      Enum.map(
        spec.post_logout_redirect_uris,
        &%{"matching_mode" => "strict", "url" => &1, "redirect_uri_type" => "logout"}
      )
  end

  # `wanted`, numbered until neither an application, nor a client, nor a provider of the name
  # HIAB would give it is there.
  defp free_slug(access, wanted, path, name) do
    wanted
    |> AppAddress.numbered()
    |> Enum.reduce_while(nil, fn slug, _none ->
      case taken?(access, slug, path, name.(slug)) do
        {:ok, true} -> {:cont, nil}
        {:ok, false} -> {:halt, {:ok, slug}}
        {:error, problem} -> {:halt, {:error, problem}}
      end
    end)
  end

  defp taken?(access, slug, path, name) do
    with {:ok, %{"results" => clients}} <-
           get(access, @oauth2 <> "?" <> URI.encode_query(%{"client_id" => slug})),
         {:ok, named} <- named(access, path, name) do
      case get(access, @applications <> "#{slug}/") do
        {:ok, _application} -> {:ok, true}
        {:error, {:refused, 404, _}} -> {:ok, clients != [] or named != []}
        {:error, problem} -> {:error, problem}
      end
    end
  end

  # -- forward auth --

  @doc """
  Has the embedded outpost check every app under `cookie_domain`: one proxy provider for the
  whole domain and its application. `external_host` is Authentik's own address, where people
  sign in. Returns what `remove_forward_auth/2` needs.
  """
  @spec add_forward_auth(map(), %{external_host: String.t(), cookie_domain: String.t()}) ::
          {:ok, map()} | {:error, term()}
  def add_forward_auth(access, %{external_host: host, cookie_domain: domain}) do
    name = &"HIAB apps (#{&1})"

    with {:ok, outpost} <- embedded_outpost(access),
         {:ok, slug} <- free_slug(access, "hiab-forward-auth", @proxy, name) do
      provider =
        access
        |> Map.take(["authorization_flow", "invalidation_flow"])
        |> Map.merge(%{
          "name" => name.(slug),
          "mode" => "forward_domain",
          "external_host" => host,
          "cookie_domain" => domain
        })

      with {:ok, made} <- create_application(access, @proxy, provider, "HIAB apps", slug) do
        made = %{"provider" => made["pk"], "application" => slug}
        check_apps_with(access, outpost, made, provider["name"])
      end
    end
  end

  defp check_apps_with(access, outpost, made, name) do
    case put_on_outpost(access, outpost, &(&1 ++ [made["provider"]])) do
      :ok -> {:ok, made}
      {:error, problem} -> undo(problem, name, remove_forward_auth(access, made))
    end
  end

  @doc "Takes the provider off the outpost and deletes it with its application."
  @spec remove_forward_auth(map(), map()) :: :ok | {:error, term()}
  def remove_forward_auth(access, %{"provider" => pk} = made) do
    with {:ok, %{"providers" => providers} = outpost} <- embedded_outpost(access),
         :ok <-
           if(pk in providers,
             do: put_on_outpost(access, outpost, &List.delete(&1, pk)),
             else: :ok
           ),
         do: delete_application(access, @proxy, made)
  end

  defp embedded_outpost_path,
    do: "/outposts/instances/?managed__iexact=goauthentik.io/outposts/embedded"

  defp outpost_path(pk), do: "/outposts/instances/#{pk}/"

  defp embedded_outpost(access) do
    case get(access, embedded_outpost_path()) do
      {:ok, %{"results" => [outpost | _]}} -> {:ok, outpost}
      {:ok, _none} -> {:error, {:unexpected, "its embedded outpost is turned off"}}
      {:error, problem} -> {:error, problem}
    end
  end

  defp put_on_outpost(access, %{"pk" => pk, "providers" => providers}, change) do
    with {:ok, _outpost} <-
           patch(access, outpost_path(pk), %{"type" => "proxy", "providers" => change.(providers)}),
         do: :ok
  end

  # -- a provider and its application --

  # Returns the provider as Authentik made it, or leaves neither. When Authentik's answer
  # was lost the provider may be there, under the name that was free right before.
  defp create_application(access, path, provider, name, slug) do
    case post(access, path, provider) do
      {:ok, made} ->
        application = %{"name" => name, "slug" => slug, "provider" => made["pk"]}

        case post(access, @applications, application) do
          {:ok, _application} ->
            {:ok, made}

          {:error, problem} ->
            made = %{"provider" => made["pk"], "application" => slug}
            undo(problem, provider["name"], delete_application(access, path, made))
        end

      {:error, problem} ->
        if Http.answer_lost?(problem),
          do: undo(problem, provider["name"], delete_named(access, path, provider["name"])),
          else: {:error, problem}
    end
  end

  defp delete_named(access, path, name) do
    with {:ok, found} <- named(access, path, name), do: delete_all(access, path, found)
  end

  defp delete_all(access, path, objects) do
    Enum.reduce_while(objects, :ok, fn object, :ok ->
      case delete(access, at(path, object)) do
        :ok -> {:cont, :ok}
        refused -> {:halt, refused}
      end
    end)
  end

  # An application is found by its slug, everything else by its id.
  defp at(path, object), do: path <> "#{object["slug"] || object["pk"]}/"

  # Each kind of object has one of the two filters and ignores the other.
  defp named(access, path, name) do
    query = URI.encode_query(%{"name" => name, "name__iexact" => name})

    with {:ok, %{"results" => found}} <- get(access, path <> "?" <> query),
         do: {:ok, Enum.filter(found, &(&1["name"] == name))}
  end

  # The application first: deleting its provider would leave it without one.
  defp delete_application(access, path, %{"provider" => pk, "application" => slug}) do
    with :ok <- delete(access, @applications <> "#{slug}/"), do: delete(access, path <> "#{pk}/")
  end

  # The problem that stopped it, and what `name` is when it could not be taken back.
  defp undo(problem, _name, :ok), do: {:error, problem}
  defp undo(problem, name, {:error, _}), do: {:error, {:left_over, [name], problem}}

  # -- an Authentik HIAB installed --

  @doc """
  The flows and the signing key a new Authentik comes with, as the `access` has them. Its
  worker makes them, so one that is missing may still be on its way.
  """
  @spec defaults(map()) :: {:ok, map()} | {:error, Http.problem()}
  def defaults(access) do
    Enum.reduce_while(
      [
        {"authorization_flow", :sign_in},
        {"invalidation_flow", :sign_out},
        {"signing_key", :keys}
      ],
      {:ok, %{}},
      fn {field, view}, {:ok, found} ->
        case default(access, field, view) do
          {:ok, id} -> {:cont, {:ok, Map.put(found, field, id)}}
          {:error, problem} -> {:halt, {:error, problem}}
        end
      end
    )
  end

  defp default(access, field, view) do
    {_view, path, what} = List.keyfind(views(), view, 0)

    with {:ok, _} = answer <- get(access, path) do
      case choices({what, answer}) do
        [{name, id} | _] when name in @defaults ->
          {:ok, id}

        _others ->
          {:error, {:unexpected, "it does not have its own #{String.replace(field, "_", " ")}"}}
      end
    end
  end

  @doc """
  Makes HIAB's own account with the first token, and returns an API token of that account.
  What is there from an earlier try is used.
  """
  @spec make_account(map()) :: {:ok, String.t()} | {:error, Http.problem()}
  def make_account(first) do
    with {:ok, role} <- find_or_make(first, "/rbac/roles/", "name", @role, %{"name" => @role}),
         {:ok, _} <-
           post(first, "/rbac/permissions/assigned_by_roles/#{role}/assign/", %{
             "permissions" => @permissions
           }),
         {:ok, user} <- find_or_make_user(first),
         {:ok, _} <- post(first, "/rbac/roles/#{role}/add_user/", %{"pk" => user}),
         {:ok, _} <-
           find_or_make(first, "/core/tokens/", "identifier", @account_token, %{
             "identifier" => @account_token,
             "intent" => "api",
             "user" => user,
             "expiring" => false,
             "description" => "Homelab-in-a-box"
           }),
         # Made with the account, and HIAB signs in with nothing but its API token.
         :ok <- delete(first, "/core/tokens/service-account-#{@account}-password/"),
         {:ok, %{"key" => key}} <- get(first, "/core/tokens/#{@account_token}/view_key/") do
      {:ok, key}
    end
  end

  defp find_or_make(first, path, field, value, attrs) do
    with {:ok, nil} <- find(first, path, field, value),
         {:ok, %{"pk" => pk}} <- post(first, path, attrs),
         do: {:ok, pk}
  end

  defp find_or_make_user(first) do
    with {:ok, nil} <- find(first, "/core/users/", "username", @account),
         {:ok, %{"user_pk" => pk}} <-
           post(first, "/core/users/service_account/", %{
             "name" => @account,
             "create_group" => false,
             "expiring" => false
           }),
         do: {:ok, pk}
  end

  defp find(first, path, field, value) do
    with {:ok, %{"results" => found}} <-
           get(first, path <> "?" <> URI.encode_query(%{field => value})) do
      {:ok, Enum.find_value(found, &if(&1[field] == value, do: &1["pk"]))}
    end
  end

  @doc """
  Deletes the first token with itself, and checks that it is refused from then on. To be
  called once Authentik runs without the variables it was made from: Authentik makes it again
  when it applies them again.
  """
  @spec delete_first_token(map()) :: :ok | {:error, Http.problem()}
  def delete_first_token(first) do
    with :works <- first_token_gone(first),
         :ok <- delete(first, "/core/tokens/#{@first_token}/"),
         :works <- first_token_gone(first),
         do: {:error, {:unexpected, "its first token still works after HIAB deleted it"}}
  end

  defp first_token_gone(first) do
    case get(first, "/core/users/me/") do
      {:ok, _me} -> :works
      {:error, {:refused, 403, _}} -> :ok
      {:error, problem} -> {:error, problem}
    end
  end

  # -- requests --

  defp get(access, path), do: request(:get, access, path, [])
  defp post(access, path, body), do: request(:post, access, path, json: body)
  defp patch(access, path, body), do: request(:patch, access, path, json: body)

  # What is gone already is deleted.
  defp delete(access, path) do
    case request(:delete, access, path, []) do
      {:ok, _} -> :ok
      {:error, {:refused, 404, _}} -> :ok
      {:error, problem} -> {:error, problem}
    end
  end

  defp request(method, %{"address" => address, "token" => token}, path, opts),
    do: Http.request(method, address <> "/api/v3" <> path, [auth: {:bearer, token}] ++ opts)
end
