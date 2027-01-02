defmodule HomelabWeb.ProviderLive.Link do
  @moduledoc """
  Linking a sign-in provider somebody runs: which one, what HIAB may use there, a test of
  that, and what linking it does. Setup and Settings both have it.

  A page attaches it in `mount/3`, which adds the assign `provider_link`, nil until `open/1`,
  and handles its events.
  """
  use HomelabWeb, :html

  import Phoenix.LiveView, only: [attach_hook: 4, start_async: 3]

  alias Homelab.{Audit, Config, Infrastructure, Settings, SignInProvider}
  alias Homelab.Auth.BreakGlass
  alias Homelab.Authentik.Install

  # What the test was made with: another answer to one of these needs another test.
  @tested ~w(kind address token client_id client_secret)

  @typedoc """
    * `params` - the answers of the form
    * `report` - what the last test found, while the answers are those it was made with. With
      `signs_in_there?`, as `Homelab.SignInProvider.signs_in_there?/2` says
    * `error` - the title and the text of what went wrong last
    * `busy` - `:check` or `:link` while HIAB is asking the provider
    * `sso` - what `Homelab.SignInProvider.on_sso/1` says for the chosen provider
  """
  @type state :: map()

  @doc """
  Attaches the form to a page. `linked` is given the socket once a provider is linked, with
  the sentence that says so, and returns the socket.
  """
  def attach(socket, linked) do
    socket
    |> assign(:provider_link, nil)
    |> attach_hook(:provider_link, :handle_event, &event/3)
    |> attach_hook(:provider_link, :handle_async, &async(&1, &2, &3, linked))
  end

  @doc "Shows an empty form."
  def open(socket) do
    [first | _] = Config.sign_in_providers()
    params = %{"kind" => first.driver_id()}
    assign(socket, :provider_link, new_link(params))
  end

  defp new_link(params) do
    %{
      params: params,
      report: nil,
      error: nil,
      busy: nil,
      sso: SignInProvider.on_sso(params["kind"])
    }
  end

  # -- events --

  defp event("open_provider_link", _params, socket), do: {:halt, open(socket)}

  defp event(event, _params, %{assigns: %{provider_link: link}} = socket)
       when event in ~w(close_provider_link change_provider_link check_provider_link link_provider) and
              (is_nil(link) or not is_nil(link.busy)),
       do: {:halt, socket}

  defp event("close_provider_link", _params, socket),
    do: {:halt, assign(socket, :provider_link, nil)}

  defp event("change_provider_link", %{"provider" => params}, socket) do
    %{params: before} = link = socket.assigns.provider_link
    params = Map.merge(before, params)

    link =
      if Map.take(params, @tested) == Map.take(before, @tested),
        do: %{link | params: params},
        else: new_link(params)

    {:halt, assign(socket, :provider_link, link)}
  end

  defp event("check_provider_link", _params, socket) do
    %{params: params} = socket.assigns.provider_link
    kind = params["kind"]

    {:halt,
     ask(socket, :check, fn ->
       with {:ok, access, report} <- SignInProvider.check(kind, params) do
         there? = SignInProvider.signs_in_there?(kind, access)
         {:ok, access, Map.put(report, :signs_in_there?, there?)}
       end
     end)}
  end

  defp event("link_provider", _params, %{assigns: %{provider_link: %{report: nil}}} = socket),
    do: event("check_provider_link", %{}, socket)

  defp event("link_provider", _params, socket) do
    %{params: params} = socket.assigns.provider_link
    user = socket.assigns[:current_user]

    {:halt,
     ask(socket, :link, fn ->
       with :ok <- keep_acme_email(params),
            {:ok, provider} <- SignInProvider.link(params["kind"], params) do
         {:ok, _} =
           Audit.log("sign_in_provider.link", "auth", nil,
             user_id: user && user.id,
             metadata: %{
               kind: provider["kind"],
               message: "Linked #{SignInProvider.name(provider)}"
             }
           )

         {:ok, provider, SignInProvider.redeploy_apps()}
       end
     end)}
  end

  defp event(_event, _params, socket), do: {:cont, socket}

  # Setup ends with a sign-in, which comes back to an address that needs a certificate, and
  # Settings can't be opened before.
  defp asks_acme_email?(certificate),
    do: not Settings.setup_completed?() and Install.asks_acme_email?(certificate)

  defp keep_acme_email(params) do
    if asks_acme_email?(SignInProvider.certificates()) do
      with {:ok, _email} <- Infrastructure.put_acme_email(params["acme_email"] || ""), do: :ok
    else
      :ok
    end
  end

  # It outlives the page: stopped halfway, it would leave at the provider what it made there.
  defp ask(socket, what, fun) do
    socket
    |> update(:provider_link, &%{&1 | busy: what, error: nil})
    |> start_async({:provider_link, what}, fn ->
      Homelab.Workers.TaskSupervisor |> Task.Supervisor.async_nolink(fun) |> Task.await(:infinity)
    end)
  end

  # -- answers --

  defp async({:provider_link, what}, result, %{assigns: %{provider_link: link}} = socket, linked)
       when is_map(link) do
    socket = assign(socket, :provider_link, %{link | busy: nil})
    {:halt, answered(what, result, socket, linked)}
  end

  defp async({:provider_link, _what}, _result, socket, _linked), do: {:halt, socket}
  defp async(_name, _result, socket, _linked), do: {:cont, socket}

  defp answered(:check, {:ok, {:ok, access, report}}, socket, _linked) do
    update(socket, :provider_link, fn %{params: params} = link ->
      chosen = Map.take(access, ~w(authorization_flow invalidation_flow signing_key))
      %{link | report: report, params: Map.merge(params, chosen)}
    end)
  end

  defp answered(:link, {:ok, {:ok, provider, apps}}, socket, linked) do
    socket
    |> assign(:provider_link, nil)
    |> linked.("#{SignInProvider.name(provider)} is linked." <> deployed(apps))
  end

  defp answered(what, {:ok, {:error, reason}}, socket, _linked),
    do: failed(socket, what, &SignInProvider.describe(reason, &1))

  # The reason can have the token in it.
  defp answered(what, {:exit, _reason}, socket, _linked) do
    failed(socket, what, fn _name ->
      "It stopped unexpectedly. HIAB's log has the reason."
    end)
  end

  defp failed(socket, what, text) do
    update(socket, :provider_link, fn link ->
      name = SignInProvider.name(link.params["kind"])

      title =
        if what == :check, do: "HIAB can't use this #{name}", else: "#{name} was not linked"

      %{link | error: {title, text.(name)}}
    end)
  end

  @doc "What became of the apps on SSO, from `Homelab.SignInProvider.redeploy_apps/0`."
  def deployed({0, []}), do: ""
  def deployed({count, []}), do: " #{apps(count)} on SSO #{be(count)} being deployed again."

  def deployed({count, refused}) do
    names = Enum.map_join(refused, ", ", fn {app, _reason} -> app.app_template.name end)
    deployed({count, []}) <> " Deploy these again yourself: #{names}."
  end

  # -- the form --

  attr :link, :map, required: true, doc: "the assign `provider_link`"
  attr :certificate, :any, required: true, doc: "the assign `provider_certificate`"

  def link_form(assigns) do
    kind = assigns.link.params["kind"]

    assigns =
      assign(assigns,
        form: to_form(assigns.link.params, as: :provider),
        kind: kind,
        name: SignInProvider.name(kind),
        busy?: assigns.link.busy != nil,
        report: assigns.link.report,
        asks_acme_email?: asks_acme_email?(assigns.certificate)
      )

    ~H"""
    <.form
      for={@form}
      id="link-provider-form"
      phx-change="change_provider_link"
      phx-submit="link_provider"
      class="flex flex-col gap-4"
      autocomplete="off"
    >
      <.input
        field={@form["kind"]}
        id="link-provider-kind"
        type="select"
        label="Provider"
        options={
          for driver <- Config.sign_in_providers(), do: {driver.display_name(), driver.driver_id()}
        }
        disabled={@busy?}
      />
      <.input
        field={@form["address"]}
        id="link-provider-address"
        type="url"
        label="Address"
        placeholder="https://auth.example.com"
        class="hl-input hl-mono"
        phx-debounce="300"
        readonly={@busy?}
      />
      <.access kind={@kind} form={@form} busy?={@busy?} />
      <div :if={@asks_acme_email?}>
        <.input
          field={@form["acme_email"]}
          id="link-provider-acme-email"
          type="email"
          label="Email for certificates"
          phx-debounce="300"
          readonly={@busy?}
        />
        <p class="hl-help text-xs">
          Signing in comes back to HIAB's own address, which needs a certificate. Let's Encrypt
          registers the account with this address.
        </p>
      </div>

      <.notice :if={@link.error} id="link-provider-error" tone="error" title={elem(@link.error, 0)}>
        {elem(@link.error, 1)}
      </.notice>

      <p :if={@busy?} id="link-provider-busy" class="hl-row hl-muted" role="status">
        <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-4" /></span>
        {if @link.busy == :check,
          do: "Trying what it may do at #{@name}…",
          else: "Making HIAB's client at #{@name}…"}
      </p>

      <div :if={@report} id="link-provider-report" class="contents">
        <.found kind={@kind} name={@name} report={@report} address={@link.params["address"]} />
        <.choices :if={@kind == "authentik"} form={@form} report={@report} busy?={@busy?} />
        <.consequences name={@name} report={@report} sso={@link.sso} />
        <.outside sso={@link.sso} name={@name} />
        <.moves :if={not @report.signs_in_there?} name={@name} />
      </div>
    </.form>
    """
  end

  attr :kind, :string, required: true
  attr :form, :any, required: true
  attr :busy?, :boolean, required: true

  defp access(%{kind: "authentik"} = assigns) do
    ~H"""
    <div>
      <.input
        field={@form["token"]}
        id="link-provider-token"
        type="password"
        label="API token"
        autocomplete="new-password"
        phx-debounce="300"
        readonly={@busy?}
      />
      <p class="hl-help text-xs">
        Of a service account that may create providers, applications and property mappings.
        Stored encrypted.
      </p>
    </div>
    """
  end

  defp access(assigns) do
    ~H"""
    <.input
      field={@form["client_id"]}
      id="link-provider-client-id"
      type="text"
      label="Client ID"
      class="hl-input hl-mono"
      phx-debounce="300"
      readonly={@busy?}
    />
    <div>
      <.input
        field={@form["client_secret"]}
        id="link-provider-client-secret"
        type="password"
        label="Client secret"
        autocomplete="new-password"
        phx-debounce="300"
        readonly={@busy?}
      />
      <p class="hl-help text-xs">
        Of a client in aut.hair with the scope <span class="hl-mono">client-registration</span>.
        Stored encrypted.
      </p>
    </div>
    """
  end

  attr :kind, :string, required: true
  attr :name, :string, required: true
  attr :report, :map, required: true
  attr :address, :string, required: true

  defp found(assigns) do
    ~H"""
    <.notice
      id="link-provider-found"
      tone="success"
      icon="hero-check-circle"
      title={
        if @kind == "authentik",
          do: "#{@name} #{@report.version} · the token may do all of it",
          else: "#{@name} · the client may register others"
      }
    >
      {if @kind == "authentik", do: "Embedded outpost at", else: "Traefik asks it at"}
      <span class="hl-mono break-all">
        {String.trim_trailing(@address, "/")}/outpost.goauthentik.io
      </span>
    </.notice>
    """
  end

  attr :form, :any, required: true
  attr :report, :map, required: true
  attr :busy?, :boolean, required: true

  defp choices(assigns) do
    assigns = assign(assigns, sign_in: elem(assigns.report.flows, 0))
    assigns = assign(assigns, sign_out: elem(assigns.report.flows, 1))

    ~H"""
    <.input
      field={@form["authorization_flow"]}
      id="link-provider-sign-in-flow"
      type="select"
      label="Sign-in flow"
      options={@sign_in}
      class="hl-input hl-mono"
      disabled={@busy?}
    />
    <.input
      field={@form["invalidation_flow"]}
      id="link-provider-sign-out-flow"
      type="select"
      label="Sign-out flow"
      options={@sign_out}
      class="hl-input hl-mono"
      disabled={@busy?}
    />
    <div>
      <.input
        field={@form["signing_key"]}
        id="link-provider-signing-key"
        type="select"
        label="Signing key"
        options={@report.keys}
        disabled={@busy?}
      />
      <p class="hl-help text-xs">For the clients HIAB makes. Your other providers keep their own.</p>
    </div>
    """
  end

  attr :name, :string, required: true
  attr :report, :map, required: true
  attr :sso, :map, required: true

  defp consequences(assigns) do
    ~H"""
    <.kv_card id="link-provider-consequences" title="On link">
      <.kv_row id="link-provider-sign-in" label="HIAB sign-in">
        {if @report.signs_in_there?,
          do: "Stays at #{@name}, with the client it has",
          else: "New OIDC client"}
        <span class="hl-mono">{SignInProvider.client_spec(true).slug}</span>
      </.kv_row>
      <.kv_row id="link-provider-forward-auth" label="Forward auth">{forward_auth(@sso)}</.kv_row>
      <.replaced_address />
      <.kv_row id="link-provider-emails" label="Email addresses">
        {if @report.emails_verified?,
          do: "HIAB is told they're verified",
          else: "HIAB is told they're not verified, because people can change their own in #{@name}"}
      </.kv_row>
    </.kv_card>
    """
  end

  defp forward_auth(%{apps: []}), do: "Apps can be set to SSO"

  defp forward_auth(%{apps: apps}) do
    count = length(apps)

    if Config.forward_auth_address(),
      do: "#{apps(count)} set to SSO #{are_restarted(count)} to ask it instead",
      else: "#{apps(count)} set to SSO #{are_restarted(count)} and can be opened again"
  end

  @doc "The forward auth address that is there without a provider, which a provider replaces."
  def replaced_address(assigns) do
    assigns = assign(assigns, :address, Config.forward_auth_address())

    ~H"""
    <.kv_row :if={@address} id="provider-replaces-address" label="Forward auth address">
      <span class="block whitespace-normal">
        Replaces <span class="hl-mono break-all">{@address}</span>
      </span>
    </.kv_row>
    """
  end

  attr :sso, :map, required: true
  attr :name, :string, required: true

  @doc "Names the apps on SSO that the provider won't check."
  def outside(assigns) do
    ~H"""
    <.notice
      :if={@sso.outside != []}
      id="provider-outside"
      tone="warning"
      title={"#{@name} checks apps under #{Config.base_domain()} only"}
    >
      These are on SSO and can't be opened with it: <span class="hl-mono break-all">{Enum.join(@sso.outside, ", ")}</span>.
      Take them off SSO first, or move them under {Config.base_domain()}.
    </.notice>
    """
  end

  attr :name, :string, required: true

  # During setup nobody signs in to HIAB yet.
  defp moves(assigns) do
    assigns = assign(assigns, signs_in?: Settings.get("oidc_issuer") not in [nil, ""])

    ~H"""
    <.notice
      :if={@signs_in?}
      id="link-provider-moves"
      tone="warning"
      title={"Sign-in to HIAB moves to #{@name}"}
    >
      It moves once you have signed in there, and works as before until then. {if BreakGlass.enabled?(),
        do: "Break-glass is armed.",
        else: "Break-glass is not armed. If #{@name} becomes unreachable, it is the only way back in."}
    </.notice>
    """
  end

  attr :link, :map, required: true

  @doc "The buttons that test and link, for a dialog's foot or under a card."
  def link_buttons(assigns) do
    assigns =
      assign(assigns,
        busy?: assigns.link.busy != nil,
        name: SignInProvider.name(assigns.link.params["kind"])
      )

    ~H"""
    <button
      id="link-provider-test"
      type="button"
      class="hl-btn hl-btn-secondary"
      phx-click="check_provider_link"
      disabled={@busy?}
    >
      {if @link.report || @link.error, do: "Test again", else: "Test"}
    </button>
    <button
      id="link-provider-submit"
      type="submit"
      form="link-provider-form"
      class="hl-btn hl-btn-primary"
      disabled={@busy? or is_nil(@link.report)}
    >
      {if @link.busy == :link, do: "Linking…", else: "Link #{@name}"}
    </button>
    """
  end

  attr :link, :map, required: true
  attr :certificate, :any, required: true

  def link_dialog(assigns) do
    ~H"""
    <.dialog
      id="link-provider-dialog"
      icon="hero-link"
      title="Link a provider"
      sub="HIAB makes a sign-in client for itself there."
      size="xl"
      on_cancel="close_provider_link"
    >
      <.link_form link={@link} certificate={@certificate} />
      <:actions>
        <button
          id="link-provider-cancel"
          type="button"
          class="hl-btn"
          phx-click="close_provider_link"
          disabled={@link.busy != nil}
        >
          Cancel
        </button>
        <.link_buttons link={@link} />
      </:actions>
    </.dialog>
    """
  end

  @doc "How many apps, as in `1 app` and `9 apps`."
  def apps(1), do: "1 app"
  def apps(count), do: "#{count} apps"

  defp be(1), do: "is"
  defp be(_count), do: "are"

  defp are_restarted(1), do: "is restarted"
  defp are_restarted(_count), do: "are restarted"
end
