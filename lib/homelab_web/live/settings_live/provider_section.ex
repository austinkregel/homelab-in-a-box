defmodule HomelabWeb.SettingsLive.ProviderSection do
  @moduledoc """
  The sign-in provider in Settings › Authentication: installing or linking one, what there is,
  whether it answers, and unlinking it.

  `attach/2` adds it to the page with the assigns of `HomelabWeb.ProviderLive.Install`,
  `Link` and `Unlink`, and

    * `provider` - what `Homelab.SignInProvider.current/0` returns
    * `provider_check` - what the provider said last: nil before it answered, `:ok`, or
      `{:error, sentence}`
  """
  use HomelabWeb, :html

  import Phoenix.LiveView,
    only: [attach_hook: 4, connected?: 1, put_flash: 3, start_async: 3]

  alias Homelab.{Config, Deployments, SignInProvider}
  alias HomelabWeb.ProviderLive.{Certificate, Confirm, Install, Link, Unlink}

  # How long after an answer the provider is asked again, while the section is open.
  @check_again_ms 30_000

  @doc "Attaches it. `reload` is given the socket when there is another provider, or none."
  def attach(socket, reload) do
    done = fn socket, said -> socket |> put_flash(:info, said) |> reload.() end

    socket
    |> assign(provider: nil, provider_check: nil, provider_timer: nil)
    |> Certificate.attach(&(&1.assigns.active_section == "authentication"))
    |> Install.attach(reload)
    |> Link.attach(done)
    |> Unlink.attach(done)
    |> attach_hook(:provider_section, :handle_event, &event/3)
    |> attach_hook(:provider_section, :handle_async, &async/3)
    |> attach_hook(:provider_section, :handle_info, &info/2)
  end

  @doc "Reads the provider, and asks it whether it answers."
  def load(socket) do
    socket
    |> assign(provider: SignInProvider.current(), provider_check: nil)
    |> Certificate.ask()
    |> check()
  end

  defp check(%{assigns: %{provider: nil}} = socket), do: socket

  defp check(socket) do
    if connected?(socket),
      do: start_async(socket, :provider_check, &SignInProvider.refresh/0),
      else: socket
  end

  defp event("register_provider_redirect", _params, socket),
    do: {:halt, start_async(socket, :provider_redirect, &SignInProvider.register_redirect/0)}

  defp event(_event, _params, socket), do: {:cont, socket}

  # An answer that comes after the provider was unlinked is about none.
  defp async(:provider_check, _result, %{assigns: %{provider: nil}} = socket),
    do: {:halt, socket}

  defp async(:provider_check, {:ok, {:ok, provider}}, socket),
    do: {:halt, socket |> assign(provider: provider, provider_check: :ok) |> check_again()}

  defp async(:provider_check, {:ok, {:error, reason}}, socket) do
    name = SignInProvider.name(socket.assigns.provider)
    failed = {:error, SignInProvider.describe(reason, name)}
    {:halt, socket |> assign(:provider_check, failed) |> check_again()}
  end

  # The reason can have the token in it.
  defp async(:provider_check, {:exit, _reason}, socket) do
    failed = {:error, "The check stopped unexpectedly. HIAB's log has the reason."}
    {:halt, socket |> assign(:provider_check, failed) |> check_again()}
  end

  defp async(:provider_redirect, {:ok, :ok}, socket),
    do: {:halt, assign(socket, :provider, SignInProvider.current())}

  defp async(:provider_redirect, {:ok, {:error, reason}}, socket) do
    name = SignInProvider.name(socket.assigns.provider)
    {:halt, put_flash(socket, :error, "Not registered. #{SignInProvider.describe(reason, name)}")}
  end

  defp async(:provider_redirect, {:exit, _reason}, socket) do
    said = "It may not be registered: that stopped unexpectedly. HIAB's log has the reason."
    {:halt, put_flash(socket, :error, said)}
  end

  defp async(_name, _result, socket), do: {:cont, socket}

  defp check_again(socket) do
    if timer = socket.assigns.provider_timer, do: Process.cancel_timer(timer)

    assign(
      socket,
      :provider_timer,
      Process.send_after(self(), :check_provider, @check_again_ms)
    )
  end

  defp info(:check_provider, %{assigns: %{active_section: "authentication"}} = socket),
    do: {:halt, check(socket)}

  defp info(:check_provider, socket), do: {:halt, socket}
  defp info(_message, socket), do: {:cont, socket}

  # -- without a provider --

  attr :progress, :map, required: true, doc: "the assign `provider_progress`"
  attr :failure, :string, required: true, doc: "the assign `provider_failure`"

  @doc "How to get one, or how far an install is."
  def none(%{progress: %{}} = assigns) do
    ~H"""
    <section id="provider-installing">
      <.section_heading title="Installing Authentik" />
      <Install.progress_list progress={@progress} />
    </section>
    """
  end

  def none(assigns) do
    assigns = assign(assigns, :by_hand?, Config.forward_auth_address() != nil)

    ~H"""
    <Install.failure :if={@failure} reason={@failure} />
    <.notice
      id="provider-none"
      tone={if(@by_hand?, do: "info", else: "warning")}
      title={if(@by_hand?, do: "HIAB is not linked to a provider", else: "No sign-in provider")}
    >
      {if @by_hand?,
        do:
          "It uses the client and the address below as they were entered. At a provider it is linked to, it looks after both.",
        else:
          "Nobody can open an app set to SSO that is deployed while there is none. One deployed before still asks the provider there was."}
      <span class="hl-row mt-2">
        <button
          id="open-provider-install"
          type="button"
          class="hl-btn hl-btn-sm hl-btn-primary"
          phx-click="open_provider_install"
        >
          Install a provider
        </button>
        <button
          id="open-provider-link"
          type="button"
          class="hl-btn hl-btn-sm hl-btn-secondary"
          phx-click="open_provider_link"
        >
          Link one you run
        </button>
      </span>
    </.notice>
    """
  end

  # -- with one --

  attr :provider, :map, required: true
  attr :check, :any, required: true, doc: "the assign `provider_check`"
  attr :certificate, :any, required: true, doc: "the assign `provider_certificate`"
  attr :user, :map, required: true, doc: "who is signed in"
  attr :own_address?, :boolean, required: true, doc: "as `Confirm.confirm_button/1` takes it"

  @doc "Which one it is, where, and whether it answers."
  def provider(assigns) do
    assigns =
      assign(assigns,
        name: SignInProvider.name(assigns.provider),
        address: assigns.provider["access"]["address"],
        app: app(assigns.provider),
        waits?: not SignInProvider.active?(assigns.provider)
      )

    ~H"""
    <div :if={@waits?} id="provider-waits" class="flex flex-col gap-3">
      <Confirm.confirm_card
        provider={@provider}
        user={@user}
        certificate={@certificate}
        own_address?={@own_address?}
      />
      <div>
        <Confirm.confirm_button
          provider={@provider}
          own_address?={@own_address?}
          page={~p"/settings?section=authentication"}
        />
      </div>
    </div>

    <.settings_group id="provider-settings" title="Provider">
      <.list_item
        id="provider"
        tone={tone(@check)}
        status={word(@check)}
        status_icon={glyph(@check)}
        busy={is_nil(@check)}
      >
        <:title>{@name} {@provider["version"]}</:title>
        <:sub>
          {@app && "In #{@app.tenant.name} · "}<span class="hl-mono">{URI.parse(@address).host}</span>
        </:sub>
        <:meta><span id="provider-checked">{checked(@check)}</span></:meta>
        <:actions>
          <a
            id="provider-open"
            class="hl-btn hl-btn-sm hl-btn-secondary"
            href={@address}
            target="_blank"
            rel="noopener"
          >
            Open {@name}
          </a>
        </:actions>
      </.list_item>
      <.setting_row
        id="provider-emails"
        label="Email addresses"
        help={emails_help(@provider, @name)}
      >
        <%= if @provider["kind"] == "authentik" do %>
          <.pill :if={@provider["emails_verified"]} tone="success">Verified</.pill>
          <.pill :if={!@provider["emails_verified"]} tone="warning">Not verified</.pill>
        <% end %>
      </.setting_row>
    </.settings_group>

    <.notice
      :if={match?({:error, _}, @check)}
      id="provider-error"
      tone="error"
      title={"#{@name} doesn't answer as it should"}
    >
      {elem(@check, 1)}
    </.notice>
    """
  end

  defp app(%{"deployment_id" => id}) when is_integer(id) do
    case Deployments.get_deployment(id) do
      {:ok, app} -> app
      {:error, :not_found} -> nil
    end
  end

  defp app(_provider), do: nil

  defp tone(nil), do: "subtle"
  defp tone(:ok), do: "success"
  defp tone({:error, _}), do: "error"

  defp word(nil), do: "Checking"
  defp word(:ok), do: "Running"
  defp word({:error, _}), do: "Not answering"

  defp glyph(nil), do: "hero-arrow-path"
  defp glyph(_check), do: nil

  defp checked(nil), do: "Checking…"
  defp checked(_check), do: "Checked just now"

  defp emails_help(%{"kind" => "authentik", "emails_verified" => true}, name),
    do: "HIAB is told they're verified. People can't change their own in #{name}."

  defp emails_help(%{"kind" => "authentik"}, name),
    do: "People can change their own in #{name}, so HIAB is told they're not verified."

  defp emails_help(_provider, name),
    do: "#{name} says with each sign-in whether the person's address is verified."

  attr :provider, :map, required: true
  attr :issuer, :string, required: true
  attr :client_id, :string, required: true
  attr :redirect_uri, :string, required: true

  @doc "HIAB's own client at the provider. HIAB keeps it, so nothing here is typed."
  def sign_in(assigns) do
    assigns = assign(assigns, :name, SignInProvider.name(assigns.provider))

    ~H"""
    <.settings_group id="provider-sign-in" title="HIAB sign-in">
      <.setting_row
        id="provider-issuer"
        label="Issuer URL"
        help={"From #{@name}'s discovery document"}
      >
        <input
          type="text"
          value={@issuer}
          aria-label="Issuer URL"
          class="hl-input hl-mono"
          readonly
        />
      </.setting_row>
      <.setting_row
        id="provider-client-id"
        label="Client ID"
        help={"Client registered in #{@name}"}
      >
        <input
          type="text"
          value={@client_id}
          aria-label="Client ID"
          class="hl-input hl-mono"
          readonly
        />
      </.setting_row>
      <.setting_row id="provider-client-secret" label="Client secret" help="Stored encrypted">
        <input
          type="password"
          value="••••••••••••••••"
          aria-label="Client secret"
          class="hl-input"
          readonly
        />
      </.setting_row>
      <%!-- `setting_row` takes its help as plain text; the URI here is mono. --%>
      <div id="provider-redirect-uri" class="hl-setting">
        <div>
          <div class="hl-setting-label">Redirect URI</div>
          <div class="hl-setting-help"><span class="hl-mono break-all">{@redirect_uri}</span></div>
        </div>
        <div class="hl-setting-control">
          <%= if SignInProvider.redirect_registered?(@provider) do %>
            <.pill tone="success">Registered in {@name}</.pill>
          <% else %>
            <.pill tone="warning">Not registered in {@name}</.pill>
            <button
              id="register-provider-redirect"
              type="button"
              class="hl-btn hl-btn-sm hl-btn-secondary"
              phx-click="register_provider_redirect"
            >
              Register it
            </button>
          <% end %>
        </div>
      </div>
    </.settings_group>
    """
  end

  attr :provider, :map, required: true

  def danger(assigns) do
    assigns =
      assign(assigns, name: SignInProvider.name(assigns.provider), app: app(assigns.provider))

    ~H"""
    <.settings_group id="provider-danger" title="Danger" danger>
      <.setting_row
        id="provider-unlink-row"
        label={"Unlink #{@name}"}
        help={"#{Unlink.keeps_running(@name, @app)} Apps set to SSO need another provider."}
      >
        <button
          id="open-provider-unlink"
          type="button"
          class="hl-btn hl-btn-danger"
          phx-click="open_provider_unlink"
        >
          Unlink…
        </button>
      </.setting_row>
    </.settings_group>
    """
  end

  @doc "Where the forward auth address comes from, when it is the provider's."
  def set_by(%{"forward_auth" => %{"address" => address}} = provider, address) do
    name = SignInProvider.name(provider)

    if provider["deployment_id"],
      do: "Set by the #{name} install",
      else: "Set when #{name} was linked"
  end

  def set_by(_provider, _address), do: nil
end
