defmodule Homelab.Test.FakeAuthentik do
  @moduledoc """
  The part of Authentik's API that `Homelab.SignInProviders.Authentik` uses, in memory, with
  the answers Authentik 2026.11.1 gives: what each token may do, names that have to be
  unique, and filters it does not know and so ignores.

      fake = FakeAuthentik.start()
      FakeAuthentik.fail(fake, "POST", "/core/applications/", 500)

  Every request `Homelab.SignInProviders.Http` makes goes to it, whatever the host, except
  one to a server of the test itself on `localhost`, and no request leaves the test. An
  endpoint that is not here fails the request.
  """

  alias Homelab.SignInProviders.Authentik
  alias Homelab.Test.PassOn

  @first_token "first-token"
  @token "hiab-token"

  # path => {app, model, the field an object is found by, unique fields, filters}
  @collections %{
    "providers/oauth2" =>
      {"authentik_providers_oauth2", "oauth2provider", "pk", ~w(name client_id),
       ~w(name client_id)},
    "providers/proxy" =>
      {"authentik_providers_proxy", "proxyprovider", "pk", ~w(name), ~w(name__iexact)},
    "core/applications" => {"authentik_core", "application", "slug", ~w(slug), ~w(name slug)},
    "propertymappings/provider/scope" =>
      {"authentik_providers_oauth2", "scopemapping", "pk", ~w(name), ~w(name managed)},
    "outposts/instances" =>
      {"authentik_outposts", "outpost", "pk", ~w(name), ~w(managed__iexact)},
    "flows/instances" => {"authentik_flows", "flow", "slug", ~w(slug), ~w(designation)},
    "crypto/certificatekeypairs" =>
      {"authentik_crypto", "certificatekeypair", "pk", ~w(name), ~w(name)},
    "rbac/roles" => {"authentik_rbac", "role", "pk", ~w(name), ~w(name)},
    "core/users" => {"authentik_core", "user", "pk", ~w(username), ~w(username)},
    "core/tokens" => {"authentik_core", "token", "identifier", ~w(identifier), ~w(identifier)},
    "policies/bindings" => {"authentik_policies", "policybinding", "pk", [], ~w(target)}
  }

  @providers ~w(providers/oauth2 providers/proxy)

  @doc """
  Starts one and sends HIAB's requests to it until the test ends. `:permissions` are those
  of the token "#{@token}", HIAB's own by default. `issuer_mode: "global"` has every client
  name Authentik's root as its issuer, in place of one of its own.
  """
  def start(opts \\ []) do
    {:ok, fake} =
      ExUnit.Callbacks.start_supervised({Agent, fn -> state(opts) end}, id: make_ref())

    previous = Application.get_env(:homelab, :sign_in_provider_req_options)
    Application.put_env(:homelab, :sign_in_provider_req_options, plug: &answer(&1, fake))

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, :sign_in_provider_req_options, previous),
        else: Application.delete_env(:homelab, :sign_in_provider_req_options)
    end)

    fake
  end

  def token, do: @token
  def first_token, do: @first_token

  @doc "The permissions of a token an operator links with: HIAB's own, and property mappings."
  def every_right do
    Authentik.permissions() ++
      ~w(authentik_providers_oauth2.add_scopemapping authentik_providers_oauth2.delete_scopemapping)
  end

  @doc "What HIAB keeps about it once it is linked."
  def access(address \\ "https://auth.example.com") do
    %{
      "address" => address,
      "token" => @token,
      "mark" => "00c0ffee",
      "authorization_flow" => "flow-implicit",
      "invalidation_flow" => "flow-provider-invalidation",
      "signing_key" => "key-self-signed",
      "email_mapping" => "mapping-hiab"
    }
  end

  @doc """
  Has requests whose method and path match answered with `outcome`: a status, `:timeout`,
  `:econnrefused`, or `:lost` for one that is carried out before its answer is lost.
  `times` is how often, and `after` how many of them go well first.
  """
  def fail(fake, method, path, outcome, opts \\ []) do
    fault = %{
      method: method,
      path: path,
      outcome: outcome,
      skip: Keyword.get(opts, :after, 0),
      times: Keyword.get(opts, :times, :always)
    }

    Agent.update(fake, &%{&1 | faults: [fault | &1.faults]})
  end

  @doc "Answers requests whose method and path match with `body`, and does nothing else."
  def answer(fake, method, path, body), do: fail(fake, method, path, {200, body})

  def heal(fake), do: Agent.update(fake, &%{&1 | faults: []})

  @doc "Changes the system settings, such as whether people may change their own address."
  def put_settings(fake, settings),
    do: Agent.update(fake, &%{&1 | settings: Map.merge(&1.settings, settings)})

  @doc "Changes which issuer every client names, see `start/1`."
  def put_issuer_mode(fake, mode), do: Agent.update(fake, &%{&1 | issuer_mode: mode})

  def permit(fake, token, permissions),
    do: Agent.update(fake, &put_in(&1.tokens[token], permissions))

  @doc "Has its first token be `key`, as an Authentik has that was started with it."
  def put_first_token(fake, key) do
    token = %{"identifier" => "authentik-bootstrap-token", "key" => key}

    Agent.update(fake, fn state ->
      tokens = state.tokens |> Map.delete(@first_token) |> Map.put(key, :all)
      put_in(%{state | tokens: tokens}.objects["core/tokens"][token["identifier"]], token)
    end)
  end

  @doc "Adds an object somebody else made, or puts it in the place of the one with its id."
  def add(fake, path, object) do
    Agent.update(fake, fn state ->
      next = if is_integer(object["pk"]), do: max(state.next, object["pk"] + 1), else: state.next
      put_in(%{state | next: next}.objects[path][object[key(path)]], object)
    end)
  end

  @doc "Binds `count` policies to the application `slug`, as somebody does there."
  def bind(fake, slug, count) do
    %{"pk" => target} = Enum.find(all(fake, "core/applications"), &(&1["slug"] == slug))

    for n <- 1..count,
        do: add(fake, "policies/bindings", %{"pk" => "#{slug}-#{n}", "target" => target})
  end

  def all(fake, path), do: fake |> Agent.get(& &1.objects[path]) |> Map.values()

  @doc "The requests so far, oldest first, each as `{method, path}`."
  def requests(fake), do: fake |> Agent.get(& &1.requests) |> Enum.reverse()

  @doc "Everything in it that only HIAB makes, to compare before and after."
  def made_by_hiab(fake) do
    for path <- @providers ++ ["core/applications", "rbac/roles", "core/users", "core/tokens"],
        object <- all(fake, path),
        object["identifier"] != "authentik-bootstrap-token",
        object["theirs"] != true,
        do: {path, object["name"] || object["username"] || object["identifier"]}
  end

  defp key(path), do: @collections |> Map.fetch!(path) |> elem(2)

  defp state(opts) do
    objects = %{
      "providers/oauth2" => [],
      "providers/proxy" => [],
      "core/applications" => [],
      "propertymappings/provider/scope" =>
        for scope <- ~w(openid profile email) do
          %{
            "pk" => "mapping-#{scope}",
            "name" => "authentik default OAuth Mapping: OpenID '#{scope}'",
            "scope_name" => scope,
            "managed" => "goauthentik.io/providers/oauth2/scope-#{scope}",
            "expression" => "..."
          }
        end,
      "outposts/instances" => [
        %{
          "pk" => "outpost",
          "name" => "authentik Embedded Outpost",
          "type" => "proxy",
          "managed" => "goauthentik.io/outposts/embedded",
          "providers" => Keyword.get(opts, :outpost_providers, [])
        }
      ],
      "flows/instances" => [
        flow("flow-explicit", "default-provider-authorization-explicit-consent", "authorization"),
        flow("flow-implicit", "default-provider-authorization-implicit-consent", "authorization"),
        flow("flow-invalidation", "default-invalidation-flow", "invalidation"),
        flow("flow-provider-invalidation", "default-provider-invalidation-flow", "invalidation")
      ],
      "crypto/certificatekeypairs" => [
        %{"pk" => "key-other", "name" => "a key of somebody's"},
        %{"pk" => "key-self-signed", "name" => "authentik Self-signed Certificate"}
      ],
      "rbac/roles" => [],
      "core/users" => [%{"pk" => 1, "username" => "akadmin", "theirs" => true}],
      "core/tokens" => [%{"identifier" => "authentik-bootstrap-token", "key" => @first_token}],
      "policies/bindings" => []
    }

    %{
      tokens: %{
        @first_token => :all,
        @token => Keyword.get(opts, :permissions, Authentik.permissions())
      },
      settings: %{"default_user_change_email" => false},
      issuer_mode: Keyword.get(opts, :issuer_mode, "per_provider"),
      objects:
        Map.new(objects, fn {path, list} -> {path, Map.new(list, &{&1[key(path)], &1})} end),
      faults: [],
      requests: [],
      next: 100
    }
  end

  defp flow(pk, slug, designation),
    do: %{"pk" => pk, "slug" => slug, "name" => slug, "designation" => designation}

  # -- requests --

  defp answer(%{host: "localhost"} = conn, _fake), do: PassOn.answer(conn)

  defp answer(conn, fake) do
    path = String.replace_prefix(conn.request_path, "/api/v3", "")
    request = {conn.method, path}

    outcome =
      Agent.get_and_update(fake, fn state ->
        take_fault(%{state | requests: [request | state.requests]}, request)
      end)

    case outcome do
      nil ->
        respond(conn, carry_out(conn, fake, path))

      :lost ->
        carry_out(conn, fake, path)
        Req.Test.transport_error(conn, :timeout)

      status when is_integer(status) ->
        respond(conn, {status, %{"detail" => "made to fail"}})

      {status, body} ->
        respond(conn, {status, body})

      reason ->
        Req.Test.transport_error(conn, reason)
    end
  end

  defp take_fault(state, {method, path}) do
    case Enum.find_index(state.faults, &(&1.method == method and String.contains?(path, &1.path))) do
      nil ->
        {nil, state}

      index ->
        fault = Enum.at(state.faults, index)
        put = &%{state | faults: List.replace_at(state.faults, index, &1)}

        cond do
          fault.skip > 0 -> {nil, put.(%{fault | skip: fault.skip - 1})}
          fault.times == :always -> {fault.outcome, state}
          fault.times > 1 -> {fault.outcome, put.(%{fault | times: fault.times - 1})}
          true -> {fault.outcome, %{state | faults: List.delete_at(state.faults, index)}}
        end
    end
  end

  defp respond(conn, {204, _}), do: Plug.Conn.send_resp(conn, 204, "")

  defp respond(conn, {status, body}) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  # A client's discovery document is for everybody.
  defp carry_out(conn, fake, "/application/o/" <> rest) do
    {"GET", [slug, ".well-known/openid-configuration"]} =
      {conn.method, String.split(rest, "/", parts: 2)}

    Agent.get(fake, fn state ->
      if is_map_key(state.objects["core/applications"], slug),
        do: {200, document("https://#{conn.host}", slug, state.issuer_mode)},
        else: not_found()
    end)
  end

  defp carry_out(conn, fake, path) do
    conn = Plug.Conn.fetch_query_params(conn)
    body = Req.Test.raw_body(conn)
    body = if body == "", do: %{}, else: Jason.decode!(body)
    "Bearer " <> token = conn |> Plug.Conn.get_req_header("authorization") |> List.first()

    Agent.get_and_update(fake, fn state ->
      case state.tokens do
        %{^token => permissions} ->
          caller = %{token: token, permissions: permissions, query: conn.query_params}
          handle(conn.method, String.split(path, "/", trim: true), body, caller, state)

        _unknown ->
          {{403, %{"detail" => "Token invalid/expired"}}, state}
      end
    end)
  end

  defp document(at, slug, issuer_mode) do
    issuers = %{"per_provider" => "#{at}/application/o/#{slug}/", "global" => "#{at}/"}

    %{
      "issuer" => Map.fetch!(issuers, issuer_mode),
      "authorization_endpoint" => "#{at}/application/o/authorize/",
      "token_endpoint" => "#{at}/application/o/token/",
      "userinfo_endpoint" => "#{at}/application/o/userinfo/",
      "grant_types_supported" => ["authorization_code"],
      "response_types_supported" => ["code"]
    }
  end

  defp handle("GET", ["core", "users", "me"], _body, _caller, state),
    do: {{200, %{"user" => %{"username" => "hiab"}}}, state}

  defp handle("GET", ["admin", "version"], _body, _caller, state),
    do: {{200, %{"version_current" => "2026.11.1"}}, state}

  defp handle("GET", ["admin", "settings"], _body, caller, state) do
    permitted(caller, "authentik_rbac.view_system_settings", state, fn ->
      {{200, state.settings}, state}
    end)
  end

  defp handle("POST", ["core", "users", "service_account"], body, caller, state) do
    permitted(caller, "authentik_core.add_user", state, fn ->
      pk = state.next
      name = body["name"]
      password = "service-account-#{name}-password"

      state =
        %{state | next: pk + 1}
        |> put_in([:objects, "core/users", pk], %{"pk" => pk, "username" => name})
        |> put_in([:objects, "core/tokens", password], %{
          "identifier" => password,
          "key" => "password",
          "user" => pk
        })

      {{200, %{"username" => name, "user_pk" => pk, "token" => "password"}}, state}
    end)
  end

  defp handle("GET", ["core", "tokens", identifier, "view_key"], _body, caller, state) do
    permitted(caller, "authentik_core.view_token_key", state, fn ->
      case state.objects["core/tokens"][identifier] do
        nil -> {not_found(), state}
        token -> {{200, %{"key" => token["key"]}}, state}
      end
    end)
  end

  defp handle(
         "POST",
         ["rbac", "permissions", "assigned_by_roles", role, "assign"],
         body,
         caller,
         state
       ) do
    permitted(caller, "authentik_rbac.assign_role_permissions", state, fn ->
      {{200, %{}},
       update_in(
         state.objects["rbac/roles"][role],
         &Map.put(&1, "permissions", body["permissions"])
       )}
    end)
  end

  defp handle("POST", ["rbac", "roles", role, "add_user"], body, caller, state) do
    permitted(caller, "authentik_rbac.change_role", state, fn ->
      state = update_in(state.objects["rbac/roles"][role], &Map.put(&1, "user", body["pk"]))
      {{204, nil}, grant(state)}
    end)
  end

  defp handle(method, segments, body, caller, state) do
    {path, id} =
      if is_map_key(@collections, Enum.join(segments, "/")),
        do: {Enum.join(segments, "/"), nil},
        else: {segments |> Enum.drop(-1) |> Enum.join("/"), List.last(segments)}

    {app, model, _key, _unique, _filters} = Map.fetch!(@collections, path)

    verb =
      Map.fetch!(
        %{"GET" => "view", "POST" => "add", "PATCH" => "change", "DELETE" => "delete"},
        method
      )

    permitted(caller, "#{app}.#{verb}_#{model}", state, fn ->
      object(method, path, id, body, caller, state)
    end)
  end

  defp object("GET", path, nil, _body, caller, state) do
    filters = @collections |> Map.fetch!(path) |> elem(4)

    found =
      state.objects[path]
      |> Map.values()
      |> Enum.filter(fn object ->
        Enum.all?(filters, fn filter ->
          field = String.replace_suffix(filter, "__iexact", "")
          caller.query[filter] in [nil, object[field]]
        end)
      end)

    if path == "policies/bindings" and not target?(state, caller.query["target"]),
      do: {{400, %{"target" => ["Select a valid choice."]}}, state},
      else: {{200, %{"results" => found, "pagination" => %{"count" => length(found)}}}, state}
  end

  defp object("POST", path, nil, body, _caller, state) do
    case invalid(path, body, state) do
      nil ->
        pk = if path in @providers, do: state.next, else: "made-#{state.next}"
        object = body |> Map.put("pk", pk) |> Map.merge(generated(path, state.next))
        state = put_in(state.objects[path][object[key(path)]], object)
        {{201, object}, grant(%{state | next: state.next + 1})}

      error ->
        {{400, error}, state}
    end
  end

  defp object(method, path, id, body, _caller, state) do
    id = if path in @providers, do: String.to_integer(id), else: id

    case {method, state.objects[path][id]} do
      {_, nil} ->
        {not_found(), state}

      {"GET", object} ->
        {{200, object}, state}

      {"PATCH", object} ->
        case invalid_change(path, body) do
          nil ->
            object = Map.merge(object, body)
            {{200, object}, put_in(state.objects[path][id], object)}

          error ->
            {{400, error}, state}
        end

      {"DELETE", object} ->
        state = %{state | tokens: Map.delete(state.tokens, object["key"])}
        state = update_in(state.objects[path], &Map.delete(&1, id))

        bound = fn {_pk, binding} -> binding["target"] == object["pk"] end
        {{204, nil}, update_in(state.objects["policies/bindings"], &Map.reject(&1, bound))}
    end
  end

  defp target?(state, target),
    do: Enum.any?(Map.values(state.objects["core/applications"]), &(&1["pk"] == target))

  defp generated("providers/oauth2", next), do: %{"client_secret" => "client-secret-#{next}"}
  defp generated("core/tokens", next), do: %{"key" => "account-token-#{next}"}
  defp generated(_path, _next), do: %{}

  # A token works for a user whose role has permissions.
  defp grant(state) do
    tokens =
      for role <- Map.values(state.objects["rbac/roles"]),
          token <- Map.values(state.objects["core/tokens"]),
          role["user"] != nil and token["user"] == role["user"],
          into: state.tokens,
          do: {token["key"], role["permissions"]}

    %{state | tokens: tokens}
  end

  defp invalid(path, body, state) do
    {_app, _model, _key, unique, _filters} = Map.fetch!(@collections, path)
    taken = for field <- unique, taken?(state.objects[path], field, body[field]), do: field

    missing =
      if path in @providers,
        do: for(flow <- ~w(authorization_flow invalidation_flow), body[flow] == nil, do: flow),
        else: []

    cond do
      taken != [] -> Map.new(taken, &{&1, ["#{&1} already exists."]})
      missing != [] -> Map.new(missing, &{&1, ["This field may not be null."]})
      true -> invalid_change(path, Map.put_new(body, "mode", "proxy"))
    end
  end

  defp taken?(_objects, _field, nil), do: false
  defp taken?(objects, field, value), do: Enum.any?(Map.values(objects), &(&1[field] == value))

  # Without a mode a proxy provider is taken to be in the mode "proxy".
  defp invalid_change("providers/proxy", body) do
    if Map.get(body, "mode", "proxy") == "proxy",
      do: %{"internal_host" => ["Internal host cannot be empty when forward auth is disabled."]}
  end

  defp invalid_change("outposts/instances", %{"providers" => providers})
       when not is_list(providers),
       do: %{"providers" => ["Expected a list of items but got type \"str\"."]}

  defp invalid_change(_path, _body), do: nil

  defp permitted(%{permissions: :all}, _permission, _state, carry_out), do: carry_out.()

  defp permitted(%{permissions: permissions}, permission, state, carry_out) do
    case permission in permissions do
      true -> carry_out.()
      false -> {{403, %{"detail" => "You do not have permission to perform this action."}}, state}
    end
  end

  defp not_found, do: {404, %{"detail" => "Not found."}}
end
