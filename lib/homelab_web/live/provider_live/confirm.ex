defmodule HomelabWeb.ProviderLive.Confirm do
  @moduledoc """
  What is left to do after a provider was installed or linked: signing in there once, which
  moves HIAB's sign-in to it. Setup and Settings both show it.
  """
  use HomelabWeb, :html

  alias Homelab.{Settings, SignInProvider}
  alias Homelab.Authentik.Roles

  attr :provider, :map, required: true, doc: "the provider that waits for it"
  attr :url, :string, default: nil, doc: "HIAB's own address, when not the endpoint's"

  def confirm_card(assigns) do
    assigns =
      assign(assigns,
        no_certificate: no_certificate(assigns.url || HomelabWeb.Endpoint.url()),
        name: SignInProvider.name(assigns.provider),
        password: SignInProvider.admin_password(assigns.provider),
        address: assigns.provider["access"]["address"],
        signs_in?: Settings.get("oidc_issuer") not in [nil, ""]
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
      </p>
    </div>
    """
  end

  defp no_certificate("https://" <> _ = url) do
    case SignInProvider.certificates() do
      {:ok, :there} ->
        nil

      {:ok, :coming} ->
        "It asks for one within five minutes. Sign in once #{url} opens without a warning."

      {:error, reason} ->
        SignInProvider.describe(reason, nil)
    end
  end

  defp no_certificate(_plain_http), do: nil

  attr :provider, :map, required: true
  attr :class, :any, default: "hl-btn hl-btn-sm hl-btn-primary"

  # At the address HIAB is known by, whichever one the page was opened at: the sign-in comes
  # back there, to the browser session it began in.
  def confirm_button(assigns) do
    ~H"""
    <a
      id="provider-confirm-sign-in"
      href={HomelabWeb.Endpoint.url() <> SignInProvider.confirm_path()}
      class={@class}
    >
      Sign in to {SignInProvider.name(@provider)}
    </a>
    """
  end
end
