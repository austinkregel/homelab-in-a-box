defmodule HomelabWeb.CatalogLive.StackFields do
  @moduledoc """
  What the install dialogs of the `Homelab.CuratedStack`s have in common: the fields of
  `Homelab.CuratedStack.Answers`, and the buttons.
  """
  use HomelabWeb, :html

  attr :id, :string, required: true, doc: "the prefix of the fields' ids"
  attr :form, :any, required: true
  attr :spaces, :list, required: true, doc: "the spaces to choose from, as `{label, value}`"
  slot :inner_block, required: true, doc: "who can reach the address"

  def address_fields(assigns) do
    ~H"""
    <.input
      field={@form[:space]}
      id={"#{@id}-space"}
      type="select"
      label="Space"
      options={@spaces}
    />
    <div>
      <.input
        field={@form[:domain]}
        id={"#{@id}-domain"}
        type="text"
        label="Address"
        class="hl-input hl-mono"
        phx-debounce="300"
      />
      <p class="hl-help text-xs">{render_slot(@inner_block)}</p>
    </div>
    """
  end

  attr :id, :string, required: true, doc: "the prefix of the fields' ids"
  attr :form, :any, required: true
  attr :addresses, :list, required: true, doc: "what the client has to allow, as `{label, url}`"

  def client_fields(assigns) do
    ~H"""
    <.kv_card
      :if={@addresses != []}
      id={"#{@id}-addresses"}
      title="Client at your identity provider"
      aside={if match?([_], @addresses), do: "Allow this address", else: "Allow these addresses"}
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
      id={"#{@id}-issuer"}
      type="text"
      label="OIDC issuer"
      class="hl-input hl-mono"
      phx-debounce="300"
    />
    <div class="grid gap-4 sm:grid-cols-2">
      <.input
        field={@form[:oidc_client_id]}
        id={"#{@id}-client-id"}
        type="text"
        label="Client ID"
        class="hl-input hl-mono"
        phx-debounce="300"
      />
      <.input
        field={@form[:oidc_client_secret]}
        id={"#{@id}-client-secret"}
        type="password"
        label="Client secret"
        class="hl-input hl-mono"
        autocomplete="new-password"
        phx-debounce="300"
      />
    </div>
    """
  end

  attr :id, :string, required: true, doc: "the prefix of the buttons' and the form's ids"
  attr :installing?, :boolean, required: true
  attr :label, :string, required: true

  def install_actions(assigns) do
    ~H"""
    <button
      id={"#{@id}-cancel"}
      type="button"
      class="hl-btn"
      phx-click="close_stack_install"
      disabled={@installing?}
    >
      Cancel
    </button>
    <button
      id={"#{@id}-submit"}
      type="submit"
      form={"#{@id}-form"}
      class="hl-btn hl-btn-primary"
      disabled={@installing?}
    >
      {if @installing?, do: "Installing…", else: @label}
    </button>
    """
  end
end
