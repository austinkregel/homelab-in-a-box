defmodule HomelabWeb.CatalogLive.PluteusStack do
  @moduledoc """
  Pluteus in the catalog: its row in the Curated list, and the dialog that asks what
  `Homelab.Pluteus.Install` needs before it is installed.
  """
  use HomelabWeb, :html

  alias Homelab.Pluteus.{Install, Roles}

  attr :spaces, :list, required: true, doc: "the spaces that have Pluteus"

  def row(assigns) do
    ~H"""
    <button
      id="catalog-stack-pluteus"
      type="button"
      class="hl-item w-full cursor-pointer text-left"
      phx-click="open_stack_install"
      phx-value-stack="pluteus"
    >
      <span class="hl-item-status hl-ink-faint" aria-hidden="true">
        <.icon name="hero-musical-note" class="hl-icon size-5" />
      </span>
      <span class="hl-item-text">
        <span class="hl-item-title block">Pluteus</span>
        <span class="hl-item-sub block">{sub(@spaces)}</span>
      </span>
      <span class="hl-mono w-60 flex-none truncate text-ink-subtle">GHCR + 1 more</span>
      <span class="hl-item-meta w-[220px]">{length(Roles.all())} apps · 1 port</span>
    </button>
    """
  end

  defp sub([]), do: "Household library for music, film, TV, books and photos."
  defp sub(spaces), do: "Installed in #{Enum.map_join(spaces, ", ", & &1.name)}"

  attr :form, :any, required: true, doc: "a form of a `Homelab.Pluteus.Install`"
  attr :installing?, :boolean, required: true
  attr :error, :string, default: nil, doc: "why the last try did not install it"

  def install_dialog(assigns) do
    assigns = assign(assigns, :addresses, Install.redirect_addresses(assigns.form[:domain].value))

    ~H"""
    <.dialog
      id="install-pluteus-dialog"
      icon="hero-musical-note"
      title="Install Pluteus"
      sub="It signs people in through your identity provider."
      size="xl"
      on_cancel="close_stack_install"
    >
      <.form
        for={@form}
        id="install-pluteus-form"
        phx-change="validate_stack_install"
        phx-submit="install_stack"
        class="flex flex-col gap-4"
        autocomplete="off"
      >
        <.notice
          :if={@error}
          id="install-pluteus-error"
          tone="error"
          title="Pluteus was not installed"
        >
          {@error}
        </.notice>
        <.input
          field={@form[:space]}
          id="install-pluteus-space"
          type="select"
          label="Space"
          options={Install.space_options()}
        />
        <div>
          <.input
            field={@form[:domain]}
            id="install-pluteus-domain"
            type="text"
            label="Address"
            class="hl-input hl-mono"
            phx-debounce="300"
          />
          <p class="hl-help text-xs">
            Reachable by anyone who can reach Traefik. Pluteus asks for sign-in itself.
          </p>
        </div>
        <.kv_card
          :if={@addresses != []}
          id="install-pluteus-addresses"
          title="Client at your identity provider"
          aside="Allow these addresses"
        >
          <.copy_row
            :for={{label, url} <- @addresses}
            label={label}
            copy_label={"Copy #{String.downcase(label)}"}
            value={url}
          />
        </.kv_card>
        <.input
          field={@form[:oidc_issuer]}
          id="install-pluteus-issuer"
          type="text"
          label="OIDC issuer"
          class="hl-input hl-mono"
          phx-debounce="300"
        />
        <div class="grid gap-4 sm:grid-cols-2">
          <.input
            field={@form[:oidc_client_id]}
            id="install-pluteus-client-id"
            type="text"
            label="Client ID"
            class="hl-input hl-mono"
            phx-debounce="300"
          />
          <.input
            field={@form[:oidc_client_secret]}
            id="install-pluteus-client-secret"
            type="password"
            label="Client secret"
            class="hl-input hl-mono"
            autocomplete="new-password"
            phx-debounce="300"
          />
        </div>
        <div class="hl-field">
          Media folders
          <div id="install-pluteus-folders" class="flex flex-col gap-2">
            <.inputs_for :let={folder} field={@form[:folders]}>
              <input type="hidden" name={"#{@form.name}[folders_sort][]"} value={folder.index} />
              <div id={"install-pluteus-folder-#{folder.index}"} class="flex items-start gap-2">
                <div class="w-36 flex-none">
                  <.input field={folder[:name]} type="text" label="Name" phx-debounce="300" />
                </div>
                <div class="min-w-0 flex-1">
                  <.input
                    field={folder[:host_path]}
                    type="text"
                    label="Host folder"
                    class="hl-input hl-mono"
                    phx-debounce="300"
                  />
                </div>
                <div class="w-32 flex-none">
                  <.input
                    field={folder[:days]}
                    type="number"
                    label="Full check (days)"
                    min="1"
                    phx-debounce="300"
                  />
                </div>
                <button
                  id={"install-pluteus-folder-#{folder.index}-remove"}
                  type="button"
                  name={"#{@form.name}[folders_drop][]"}
                  value={folder.index}
                  class="hl-btn hl-btn-icon mt-[22px]"
                  aria-label={"Remove folder #{folder.index + 1}"}
                  phx-click={JS.dispatch("change")}
                >
                  <.icon name="hero-x-mark" class="hl-icon size-4" />
                </button>
              </div>
            </.inputs_for>
            <input type="hidden" name={"#{@form.name}[folders_drop][]"} />
            <button
              id="install-pluteus-folder-add"
              type="button"
              name={"#{@form.name}[folders_sort][]"}
              value="new"
              class="hl-btn hl-btn-sm self-start"
              phx-click={JS.dispatch("change")}
            >
              <.icon name="hero-plus" class="hl-icon size-4" />Add folder
            </button>
          </div>
          <span class="hl-help">
            Mounted read-only and left out of backups. User 1000 has to be able to read each one,
            and Pluteus reads it only while it holds a file at <span class="hl-mono">.pluteus/mount-check</span>.
          </span>
        </div>
      </.form>
      <:actions>
        <button
          id="install-pluteus-cancel"
          type="button"
          class="hl-btn"
          phx-click="close_stack_install"
          disabled={@installing?}
        >
          Cancel
        </button>
        <button
          id="install-pluteus-submit"
          type="submit"
          form="install-pluteus-form"
          class="hl-btn hl-btn-primary"
          disabled={@installing?}
        >
          {if @installing?, do: "Installing…", else: "Install Pluteus"}
        </button>
      </:actions>
    </.dialog>
    """
  end
end
