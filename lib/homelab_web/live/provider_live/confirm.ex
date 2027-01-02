defmodule HomelabWeb.ProviderLive.Confirm do
  @moduledoc """
  What is left to do after a provider was installed or linked: signing in there once, which
  moves HIAB's sign-in to it. Setup and Settings both show it.
  """
  use HomelabWeb, :html

  alias Homelab.Auth.BreakGlass
  alias Homelab.Authentik.Roles
  alias Homelab.{Settings, SignInProvider}

  attr :provider, :map, required: true, doc: "the provider that waits for it"
  attr :user, :map, required: true, doc: "who is signed in, or nil"
  attr :browser, :string, default: nil, doc: "the id of the browser session in setup"
  attr :certificate, :any, required: true, doc: "the assign `provider_certificate`"
  attr :own_address?, :boolean, required: true, doc: "what `own_address?/1` says of the page"

  def confirm_card(assigns) do
    %{provider: provider, user: user, browser: browser} = assigns
    password = SignInProvider.admin_password(provider)
    shown? = password != nil and SignInProvider.shows_admin_password?(provider, user, browser)
    signs_in? = Settings.get("oidc_issuer") not in [nil, ""]

    assigns =
      assign(assigns,
        no_certificate: no_certificate(assigns.certificate, HomelabWeb.Endpoint.url()),
        name: SignInProvider.name(provider),
        password: if(shown?, do: password),
        kept_from_here?: password != nil and not shown?,
        address: provider["access"]["address"],
        signs_in?: signs_in?,
        # A session is for one address, and while nobody can sign in it is the only claim
        # to the password and to setup.
        leaves?: not assigns.own_address? and not signs_in? and (shown? or user != nil),
        url: HomelabWeb.Endpoint.url()
      )

    ~H"""
    <div id="provider-confirm" class="flex flex-col gap-4">
      <.notice id="provider-confirm-notice" tone="info" title={"Sign in to #{@name} once"}>
        {if @signs_in?,
          do:
            "HIAB's own sign-in moves there when you have, as an administrator. Until then it works as before.",
          else: "HIAB signs people in there from then on. You become its administrator."}
      </.notice>
      <.notice
        :if={@no_certificate}
        id="provider-confirm-certificate"
        tone="warning"
        title="HIAB has no certificate yet"
      >
        {@no_certificate}
      </.notice>
      <.kv_card :if={@password} id="provider-admin" title={"#{@name}'s administrator"}>
        <.kv_row label="Address">
          <a href={@address} target="_blank" rel="noopener" class="hl-mono">{@address}</a>
        </.kv_row>
        <.copy_row label="User" copy_label="Copy the user name" value={Roles.first_admin()} />
        <.copy_row label="First password" copy_label="Copy the password" value={@password} />
      </.kv_card>
      <p :if={@password} id="provider-admin-help" class="hl-help">
        Write the password down, or change it in {@name}. HIAB forgets it when you have signed in.
        Until then only an administrator sees it, and the browser it was installed from.
      </p>
      <.notice
        :if={@leaves?}
        id="provider-confirm-leaves"
        tone="warning"
        title={"HIAB won't know this browser at #{@url}"}
      >
        <span :if={@password}>
          Write the first password down before you go on. It isn't shown there.
        </span>
        <span :if={@user} id="provider-confirm-leaves-arm">
          You have to use break-glass there once more, with a new token. Run this on the host for it:
          <code class="hl-mono break-all select-all">{BreakGlass.arm_command()}</code>
        </span>
      </.notice>
      <.notice
        :if={@kept_from_here?}
        id="provider-admin-elsewhere"
        tone="info"
        title={"#{@name}'s first password is shown in the browser that installed it"}
      >
        If that browser is gone, run this on the host, and sign in at
        <a href={~p"/auth/break-glass"} class="hl-mono">/auth/break-glass</a>
        with what it prints:
        <code id="provider-admin-arm" class="hl-mono break-all select-all">
          {BreakGlass.arm_command()}
        </code>
      </.notice>
    </div>
    """
  end

  defp no_certificate({:ok, :coming}, "https://" <> _ = url),
    do: "It asks for one within five minutes. Sign in once #{url} opens without a warning."

  defp no_certificate({:error, reason}, "https://" <> _),
    do: SignInProvider.describe(reason, nil)

  # There is one, that is not known yet, or HIAB is at a plain http:// address.
  defp no_certificate(_certificate, _url), do: nil

  @doc "Whether the page at `uri` was opened at the address HIAB is known by."
  def own_address?(uri), do: URI.parse(uri).host == HomelabWeb.Endpoint.host()

  attr :provider, :map, required: true
  attr :own_address?, :boolean, required: true, doc: "what `own_address?/1` says of the page"
  attr :page, :string, required: true, doc: "the path of the page"
  attr :class, :any, default: "hl-btn hl-btn-sm hl-btn-primary"

  # The sign-in comes back to the address HIAB is known by, to the browser session it began
  # in, so it can't begin anywhere else.
  def confirm_button(%{own_address?: true} = assigns) do
    ~H"""
    <.form
      for={%{}}
      id="provider-confirm-form"
      action={SignInProvider.confirm_path()}
      method="post"
    >
      <button id="provider-confirm-sign-in" type="submit" class={@class}>
        Sign in to {SignInProvider.name(@provider)}
      </button>
    </.form>
    """
  end

  def confirm_button(assigns) do
    assigns = assign(assigns, :url, HomelabWeb.Endpoint.url())

    ~H"""
    <a
      id="provider-confirm-elsewhere"
      href={@url <> @page}
      target="_blank"
      rel="noopener"
      class={@class}
    >
      Go on at {@url}
    </a>
    """
  end
end
