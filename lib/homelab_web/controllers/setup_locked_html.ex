defmodule HomelabWeb.SetupLockedHTML do
  @moduledoc """
  What `HomelabWeb.Plugs.RequireSetupAdmin` shows in place of the setup wizard.
  """
  use HomelabWeb, :html

  alias Homelab.Auth.BreakGlass

  attr :user, :map, required: true, doc: "who is signed in, or nil"
  attr :sign_in?, :boolean, required: true, doc: "whether HIAB has somewhere to sign in"
  attr :break_glass?, :boolean, required: true, doc: "whether break-glass is armed"

  def page(assigns) do
    ~H"""
    <main>
      <.auth_page id="setup-locked" variant="card" context="Setup">
        <:title subtitle="Setup isn't finished, and HIAB has an administrator already.">
          An administrator has to sign in
        </:title>
        <p :if={@user} id="setup-locked-user">
          You are signed in as {@user.name || @user.email}, who is not an administrator.
        </p>
        <a
          :if={@sign_in?}
          id="setup-locked-sign-in"
          href={~p"/auth/oidc"}
          class="hl-btn hl-btn-primary hl-btn-lifted justify-center"
        >
          Sign in
        </a>
        <a
          :if={@break_glass?}
          id="setup-locked-break-glass"
          href={~p"/auth/break-glass"}
          class="hl-btn hl-btn-secondary justify-center"
        >
          Use break-glass
        </a>
        <p :if={!@break_glass?} id="setup-locked-arm" class="hl-help">
          {if @sign_in?,
            do: "If you can't sign in, arm break-glass on the host and open this page again:",
            else:
              "There is nowhere to sign in yet. Arm break-glass on the host and open this page again:"}
          <code class="hl-mono break-all select-all">{BreakGlass.arm_command()}</code>
        </p>
      </.auth_page>
    </main>
    """
  end
end
