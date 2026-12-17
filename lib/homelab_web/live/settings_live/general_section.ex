defmodule HomelabWeb.SettingsLive.GeneralSection do
  @moduledoc """
  The General section of Settings: the instance name, its base domain, and the extra
  wildcard certificates routes may reuse.
  """
  use HomelabWeb, :html

  attr :general_form, :map, required: true
  attr :instance_name, :string, required: true
  attr :base_domain, :string, required: true
  attr :wildcard_domains, :string, required: true

  def section(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">General</h2>
      <.form
        for={@general_form}
        id="general-form"
        phx-submit="save_general"
        class="space-y-4 max-w-md"
      >
        <div>
          <.input
            name="general[instance_name]"
            value={@instance_name}
            type="text"
            label="Instance Name"
            placeholder="My Homelab"
          />
        </div>
        <div>
          <.input
            name="general[base_domain]"
            value={@base_domain}
            type="text"
            label="Base Domain"
            placeholder="lab.example.com"
          />
        </div>
        <div>
          <.input
            name="general[wildcard_domains]"
            value={@wildcard_domains}
            type="text"
            label="Additional wildcard certificates"
            placeholder="*.example.com, *.lab.example.com"
          />
          <p class="mt-1.5 text-xs text-base-content/60">
            Comma-separated. A route exactly one label under any of these reuses that
            wildcard instead of requesting a certificate of its own.
            <span class="font-mono">*.{@base_domain}</span>
            is always included. Each entry needs your DNS token to have authority over that
            zone, since the wildcard is issued over a DNS-01 challenge.
          </p>
        </div>
        <.button
          type="submit"
          label="Save"
          class="px-5 py-2.5 rounded-lg bg-primary text-primary-content text-sm font-semibold shadow-md shadow-primary/25 hover:shadow-lg hover:shadow-primary/30 transition-all cursor-pointer"
        />
      </.form>
    </div>
    """
  end
end
