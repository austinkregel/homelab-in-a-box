defmodule HomelabWeb.DeploymentSettings do
  @moduledoc """
  The Settings tab: one form over the whole configuration of a deployment.

  The page is a stack of `settings_group`s — Version, Network, Runtime, Resources, Health
  check, Danger — each a list of `setting_row`s, with the ports, routes and TCP routes in
  table wells inside the Network group. The read view and the editor are the same groups
  and rows: reading shows each value, editing puts its control in the same place. One
  save bar carries Discard and Review for every group, and the review dialog lists the
  combined change before the container is recreated.

  Everything is rendered from a `SettingsForm`, and every value shown is the EFFECTIVE
  one. A control that reads "inherit" tells the operator nothing they did not already
  know and hides the one thing they came to find out, so the catalog's own command is
  typed into the field and every capability is listed with the ones that are on ticked.
  Whether that value is stored as an override is settled at save time by comparison —
  see `SettingsForm.override_or_inherit/3`.
  """

  use HomelabWeb, :html

  alias Homelab.Deployments.Datastore.Connection
  alias Homelab.Deployments.Findings
  alias Homelab.Deployments.GpuSpec
  alias Homelab.Deployments.Netns
  alias Homelab.Deployments.RuntimeSpec
  alias Homelab.Deployments.SettingsForm
  alias Phoenix.LiveView.JS

  @restart_policies [
    {"on-failure", "On failure (up to 3 times)"},
    {"always", "Always"},
    {"unless-stopped", "Unless stopped"},
    {"no", "Never"}
  ]

  @auth_choices [
    {"public", "None"},
    {"sso_protected", "SSO"},
    {"private", "LAN only"}
  ]

  @health_modes [{"path", "HTTP path"}, {"command", "Command"}, {"none", "None"}]

  @health_forms [{"true", "Shell"}, {"false", "Exec"}]

  attr :admin?, :boolean, required: true, doc: "whether the viewer may delete the deployment"
  attr :form, SettingsForm, required: true
  attr :base, SettingsForm, required: true
  attr :deployment, :map, required: true
  attr :editing, :boolean, default: false
  attr :netns_candidates, :list, default: []

  attr :gpu_kinds, :any,
    default: :not_read,
    doc: """
    the GPU resource kinds the swarm's nodes advertise: `{:ok, kinds}` or
    `{:error, reason}` once read, `:not_read` under Swarm before the editor reads them,
    and `:not_swarm` on an orchestrator with no Swarm placement, where the Swarm rows
    are left out
    """

  attr :available_tags, :any, default: :idle
  attr :show_prereleases, :boolean, default: false
  attr :review, :list, default: nil
  attr :netns_donor, :any, default: nil
  attr :netns_children, :list, default: []
  attr :netns_donor_env, :map, default: %{}

  def settings_tab(assigns) do
    assigns =
      assigns
      |> assign(:diff, SettingsForm.diff(assigns.base, assigns.form))
      |> assign(:network_findings, Findings.network(assigns.form))
      |> assign(:health_findings, Findings.health(assigns.form))

    ~H"""
    <.form
      for={%{}}
      id="settings-form"
      phx-change="settings_changed"
      phx-submit="save_settings"
      class="hl-settings"
    >
      <.version_group
        form={@form}
        base={@base}
        deployment={@deployment}
        editing={@editing}
        tags={@available_tags}
        show_prereleases={@show_prereleases}
      />
      <.network_group
        form={@form}
        deployment={@deployment}
        editing={@editing}
        netns_candidates={@netns_candidates}
        findings={@network_findings}
        netns_donor={@netns_donor}
        netns_children={@netns_children}
        netns_donor_env={@netns_donor_env}
      />
      <.runtime_group form={@form} deployment={@deployment} editing={@editing} />
      <.resources_group form={@form} base={@base} editing={@editing} gpu_kinds={@gpu_kinds} />
      <.health_group form={@form} editing={@editing} findings={@health_findings} />
      <.danger_group :if={@admin?} deployment={@deployment} />
    </.form>

    <div :if={@editing && @diff != []} class="sticky bottom-0 z-30">
      <.savebar id="settings-savebar" changes={Enum.map(@diff, & &1.label)}>
        <:consequence>
          <.pill id="settings-savebar-consequence" tone="warning">Recreates the container</.pill>
        </:consequence>
        <:actions>
          <button id="settings-discard" type="button" class="hl-btn" phx-click="settings_discard">
            Discard
          </button>
          <button
            id="settings-review-open"
            type="button"
            class="hl-btn hl-btn-primary"
            phx-click="settings_review"
          >
            Review &amp; recreate
          </button>
        </:actions>
      </.savebar>
    </div>

    <.review_dialog :if={@review} deployment={@deployment} rows={@review} />
    """
  end

  # ------------------------------------------------------------------
  # Version
  # ------------------------------------------------------------------

  defp version_group(assigns) do
    assigns =
      assign(assigns, :pinned, assigns.form.image != assigns.deployment.app_template.image)

    ~H"""
    <.settings_group id="settings-group-version" title="Version">
      <.setting_row
        id="settings-row-image"
        label="Image"
        help={
          if @editing,
            do:
              "Changing it recreates the container. Read the app's release notes before skipping versions. Clear it to follow the catalog again.",
            else:
              "Changing it recreates the container. Read the app's release notes before skipping versions."
        }
      >
        <input
          :if={@editing}
          type="text"
          id="settings-image"
          name="settings[image]"
          value={@form.image}
          autocomplete="off"
          aria-label="Image"
          class="hl-input hl-mono"
        />
        <.read_value :if={!@editing} id="settings-image-value" mono>{@form.image}</.read_value>
        <:note>
          <span :if={@pinned} id="settings-image-pinned">
            Pinned · the catalog has {@deployment.app_template.image}
          </span>
          <span :if={!@pinned} id="settings-image-catalog">Catalog default</span>
        </:note>
      </.setting_row>

      <%!-- Said BEFORE the operator commits, because the expensive half of this mistake
            -- skipping an app's required intermediate versions -- is not recoverable
            from this screen. Shown only when the image actually moved: a version change
            is not a port tweak, and every other edit on this page is. --%>
      <div :if={@editing && @form.image != @base.image} class="px-6 pb-4">
        <.notice id="settings-image-warning" tone="warning" title="This recreates the container.">
          The app is briefly unavailable, and its data is left in place. Check the app's own
          upgrade notes first — some (GitLab, Nextcloud, Mastodon) must be upgraded
          one version at a time, and skipping releases can leave the install unrecoverable.
        </.notice>
      </div>

      <.setting_row
        :if={@editing && @tags != :idle}
        id="settings-available-versions"
        label="Versions"
        help="From the registry, newest first. Picking one fills in the image."
      >
        <span :if={@tags == {:ok, []}} id="settings-tags-empty" class="hl-subtle">
          The registry lists no versions to show here.
        </span>
        <span :if={@tags == :loading} id="settings-tags-loading" class="hl-subtle">
          Asking the registry…
        </span>
        <span :if={match?({:error, _}, @tags)} id="settings-tags-error" class="hl-subtle">
          The registry did not answer — type a tag into the image instead.
        </span>
      </.setting_row>

      <%!-- Up to fifty tags, so they wrap across the whole group under their label rather
            than inside the 300px control column. --%>
      <div
        :if={@editing && match?({:ok, [_ | _]}, @tags)}
        id="settings-tags"
        class="hl-row px-6 pb-4"
        role="group"
        aria-label="Versions"
      >
        <button
          :for={tag <- elem(@tags, 1)}
          id={"settings-tag-#{tag.tag}"}
          type="button"
          phx-click="settings_select_tag"
          phx-value-tag={tag.tag}
          aria-pressed={to_string(tagged?(@form.image, tag.tag))}
          class={[
            "hl-btn hl-btn-sm hl-btn-secondary",
            tagged?(@form.image, tag.tag) && "hl-primary"
          ]}
        >
          {tag.tag}
        </button>
      </div>

      <.setting_row
        :if={@editing && (@tags == :loading || match?({:ok, _}, @tags))}
        id="settings-row-prereleases"
        label="Include prereleases"
        help="When off, alpha, beta, release-candidate and dev tags are left out of the list."
      >
        <.switch
          id="settings-prereleases-toggle"
          checked={@show_prereleases}
          label="Include prereleases"
          phx-click="settings_toggle_prereleases"
        />
      </.setting_row>
    </.settings_group>
    """
  end

  # ------------------------------------------------------------------
  # Network
  # ------------------------------------------------------------------

  defp network_group(assigns) do
    assigns =
      assigns
      |> assign(:allowed, SettingsForm.allowed_exposures(assigns.form))
      |> assign(:auth_choices, @auth_choices)
      |> assign(
        :guarded,
        Enum.filter(assigns.form.ports, &SettingsForm.guarded?(assigns.form, &1))
      )

    ~H"""
    <.settings_group id="settings-group-network" title="Network">
      <.reach_row form={@form} netns_candidates={@netns_candidates} />

      <.setting_row
        id="settings-row-namespace"
        label="Network"
        help="Sharing another container's network sends all its traffic through that container, such as a VPN client."
      >
        <select
          :if={@editing}
          id="settings-namespace"
          name="settings[namespace]"
          aria-label="Network"
          class="hl-input"
        >
          <option value="own" selected={@form.namespace == "own"}>Its own network</option>
          <option value="host" selected={@form.namespace == "host"}>The host's network</option>
          <option
            :if={@netns_candidates != []}
            value="donor"
            selected={@form.namespace == "donor"}
          >
            Through another container
          </option>
        </select>
        <.read_value :if={!@editing} id="settings-namespace-value">
          {namespace_label(@form, @netns_candidates)}
        </.read_value>
      </.setting_row>

      <.setting_row
        :if={@editing && @form.namespace == "donor"}
        id="settings-row-donor"
        label="Through"
        help="The container whose network this one uses."
      >
        <select id="settings-donor" name="settings[donor_id]" aria-label="Through" class="hl-input">
          <option
            :for={candidate <- @netns_candidates}
            value={to_string(candidate.id)}
            selected={@form.donor_id == to_string(candidate.id)}
          >
            {candidate.app_template.name}
          </option>
        </select>
      </.setting_row>

      <.netns_relationship
        donor={@netns_donor}
        children={@netns_children}
        donor_env={@netns_donor_env}
      />

      <.setting_row
        id="settings-row-ports"
        label="Ports"
        help="What the app listens on inside the container, and who can reach each one."
      >
        <button
          :if={@editing}
          id="settings-add-port"
          type="button"
          phx-click="settings_add_port"
          class="hl-btn hl-btn-sm hl-btn-secondary"
        >
          <.icon name="hero-plus-mini" class="hl-icon size-4" />Add port
        </button>
        <.read_value :if={!@editing} id="settings-ports-count">
          {count_label(length(@form.ports), "port", "ports")}
        </.read_value>
        <:note :if={@form.ports == []}>
          No ports yet. Add the port the app listens on inside the container.
        </:note>
      </.setting_row>

      <.ports_well :if={@form.ports != []} form={@form} editing={@editing} allowed={@allowed} />

      <div
        :if={@guarded != [] || @findings != []}
        id="settings-network-findings"
        class="px-6 pb-4 flex flex-col gap-2"
      >
        <.notice
          :for={port <- @guarded}
          tone="warning"
          title={"Binding dropped on port #{port["internal"]}"}
        >
          {auth_word(@form)} applies per route, so a host binding on the routed port
          would answer with nothing in front of it. The binding is dropped on save.
        </.notice>
        <.findings list={@findings} />
      </div>

      <%= if @form.namespace != "host" do %>
        <.setting_row
          id="settings-row-auth"
          label="Authentication"
          help="Applies to every route, including ones you add."
        >
          <.choices
            :if={@editing}
            id="settings-auth"
            name="settings[auth]"
            label="Authentication"
            options={@auth_choices}
            selected={@form.auth}
          />
          <.read_value :if={!@editing} id="settings-auth-value">{auth_label(@form.auth)}</.read_value>
        </.setting_row>

        <.setting_row
          id="settings-row-routes"
          label="Routes"
          help="Hostnames the proxy answers for. The primary route takes the whole host."
        >
          <button
            :if={@editing}
            id="settings-add-route"
            type="button"
            phx-click="settings_add_route"
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            <.icon name="hero-plus-mini" class="hl-icon size-4" />Add route
          </button>
          <.read_value :if={!@editing} id="settings-routes-count">
            {count_label(length(SettingsForm.live_routes(@form)), "route", "routes")}
          </.read_value>
          <:note :if={@form.routes == []}>
            No routes. Add a hostname to go live — until then the app isn't reachable
            externally. A blank path sends the whole host; rows sharing a host may reach
            different ports.
          </:note>
        </.setting_row>

        <.routes_well
          :if={@form.routes != []}
          form={@form}
          editing={@editing}
          deployment={@deployment}
        />

        <.setting_row
          id="settings-row-backend-scheme"
          label="Backend protocol"
          help="How the proxy talks to the container. Browsers get HTTPS either way; an app that serves TLS itself answers plain HTTP with 400 Bad Request."
        >
          <select
            :if={@editing}
            id="settings-backend-scheme"
            name="settings[backend_scheme]"
            aria-label="Backend protocol"
            class="hl-input"
          >
            <option value="http" selected={@form.backend_scheme != "https"}>HTTP</option>
            <option value="https" selected={@form.backend_scheme == "https"}>HTTPS</option>
          </select>
          <.read_value :if={!@editing} id="settings-backend-scheme-value">
            {if @form.backend_scheme == "https", do: "HTTPS", else: "HTTP"}
          </.read_value>
        </.setting_row>

        <.setting_row
          id="settings-row-sticky"
          label="Sticky sessions"
          help="Keeps each client on one replica, so a websocket reconnect doesn't land on another. Only matters with more than one replica."
        >
          <.form_switch
            :if={@editing}
            id="settings-sticky"
            name="settings[sticky]"
            checked={@form.sticky}
            label="Sticky sessions"
          />
          <.read_value :if={!@editing} id="settings-sticky-value">
            {if @form.sticky, do: "On", else: "Off"}
          </.read_value>
        </.setting_row>

        <.tcp_routes form={@form} editing={@editing} deployment={@deployment} />
      <% end %>
    </.settings_group>
    """
  end

  # The derived summary. Not a control: it restates the ports and routes as the sentences
  # an operator actually wants ("published on 0.0.0.0:2222", "https://git.example.com →
  # :3000"), so the answer to "can I get to this?" does not have to be reassembled from
  # three tables. Derived from the form rather than stored, so it cannot describe a
  # configuration the form does not hold.
  defp reach_row(assigns) do
    assigns =
      assigns
      |> assign(:exposure, SettingsForm.exposure(assigns.form))
      |> assign(:lines, summary_lines(assigns.form))

    ~H"""
    <.setting_row id="settings-reach" label="How it's reached">
      <div class="hl-row justify-end">
        <span id="settings-reach-exposure" class="hl-tag">{exposure_label(@exposure)}</span>
        <span :if={@form.namespace == "donor"} class="hl-tag">
          via {donor_name(@netns_candidates, @form.donor_id)}
        </span>
        <span :if={@form.namespace == "host"} class="hl-tag">host namespace</span>
      </div>
      <:note :for={{key, value} <- @lines}>
        {key} · <span class="hl-mono">{value}</span>
      </:note>
      <:note :if={@lines == []}>
        Not reachable from anywhere. Nothing is published and no route points at it — only
        containers on its own network can talk to it.
      </:note>
    </.setting_row>
    """
  end

  defp summary_lines(form) do
    routes =
      for route <- SettingsForm.live_routes(form) do
        {"Route",
         "https://#{route["host"]}#{route["path_prefix"]} → :#{blank(route["port"], "?")}"}
      end

    published =
      for port <- form.ports, port["exposure"] == "host", present?(port["internal"]) do
        if form.namespace == "host" do
          {"On host",
           ":#{port["internal"]} #{upcase(port["protocol"])} — shared namespace, nothing mapped"}
        else
          binding = "#{port["host_ip"] || "0.0.0.0"}:#{blank(port["external"], port["internal"])}"
          {"Published", "#{binding} → :#{port["internal"]} #{upcase(port["protocol"])}"}
        end
      end

    unreachable =
      for port <- form.ports,
          port["exposure"] == "proxy",
          not SettingsForm.routed?(form, port["internal"]) do
        {"Unreachable", ":#{port["internal"]} — set to proxied, but no route points here"}
      end

    routes ++ published ++ unreachable
  end

  # Both sides of a shared namespace, on the page of whichever container is looking.
  #
  # The derived firewall values are shown because they are COMPUTED rather than typed: a
  # 502 through Traefik is almost always a port missing from this list, and there is
  # nothing in any log that says so.
  defp netns_relationship(assigns) do
    ~H"""
    <.setting_row
      :if={@donor}
      id="settings-row-netns-donor"
      label="Traffic leaves through"
      help="This container has no network of its own; it uses this one's."
    >
      <.link
        id="settings-netns-donor-link"
        navigate={~p"/deployments/#{@donor.id}"}
        class="font-medium text-[color:var(--primary-text)] hover:underline"
      >
        {@donor.app_template.name}
      </.link>
    </.setting_row>

    <.setting_row
      :if={@children != []}
      id="settings-row-netns-children"
      label="Sharing its network"
      help="Containers whose traffic leaves through this one, with the ports each declares."
    >
      <ul class="flex flex-col items-end gap-1">
        <li :for={child <- @children} class="hl-row justify-end">
          <.link
            navigate={~p"/deployments/#{child.id}"}
            class="font-medium text-[color:var(--primary-text)] hover:underline"
          >
            {child.app_template.name}
          </.link>
          <span class="hl-mono hl-subtle">{format_ports(Netns.declared_ports(child))}</span>
        </li>
      </ul>
      <:note :for={{key, value} <- Enum.sort(@donor_env)}>
        <span class="hl-mono">{key}={value}</span>
      </:note>
    </.setting_row>
    """
  end

  defp ports_well(assigns) do
    ~H"""
    <.table_well
      id="settings-ports"
      rows={Enum.with_index(@form.ports)}
      row_id={fn {_port, idx} -> "settings-port-#{idx}" end}
    >
      <:col :let={{port, idx}} label="Port">
        <input
          :if={@editing}
          type="text"
          inputmode="numeric"
          name={"settings[ports][#{idx}][internal]"}
          value={port["internal"]}
          aria-label="Container port"
          class="hl-input hl-mono w-24"
        />
        <span :if={!@editing} class="hl-mono">{port["internal"]}</span>
      </:col>
      <:col :let={{port, idx}} label="Protocol">
        <select
          :if={@editing}
          name={"settings[ports][#{idx}][protocol]"}
          aria-label="Protocol"
          class="hl-input w-24"
        >
          <option :for={proto <- ~w(tcp udp)} value={proto} selected={proto == port["protocol"]}>
            {String.upcase(proto)}
          </option>
        </select>
        <span :if={!@editing}>{upcase(port["protocol"])}</span>
      </:col>
      <:col :let={{port, idx}} label="For">
        <div class="hl-row flex-nowrap">
          <input
            :if={@editing}
            type="text"
            name={"settings[ports][#{idx}][description]"}
            value={port["description"]}
            placeholder="what it's for"
            aria-label="Description"
            class="hl-input min-w-0"
          />
          <span :if={!@editing}>{blank(port["description"], "—")}</span>
          <span class="hl-tag hl-mono">{port["role"]}</span>
        </div>
        <input type="hidden" name={"settings[ports][#{idx}][role]"} value={port["role"]} />
      </:col>
      <:col :let={{port, idx}} label="Exposure">
        <select
          :if={@editing && length(@allowed) > 1}
          name={"settings[ports][#{idx}][exposure]"}
          aria-label={"Exposure for port #{port["internal"]}"}
          class="hl-input min-w-44"
        >
          <option
            :for={value <- ~w(proxy host internal)}
            value={value}
            selected={port["exposure"] == value}
            disabled={value not in @allowed}
          >
            {port_exposure_label(value)}
          </option>
        </select>
        <span :if={!@editing || length(@allowed) == 1}>
          {port_exposure_label(port["exposure"])}
        </span>
        <input
          :if={@editing && length(@allowed) == 1}
          type="hidden"
          name={"settings[ports][#{idx}][exposure]"}
          value={port["exposure"]}
        />
      </:col>
      <:col :let={{port, idx}} label="Reached at">
        <.port_detail form={@form} port={port} idx={idx} editing={@editing} />
      </:col>
      <:action :let={{port, idx}} :if={@editing}>
        <button
          type="button"
          phx-click="settings_remove_port"
          phx-value-index={idx}
          aria-label={"Remove port #{port["internal"]}"}
          class="hl-btn hl-btn-icon"
        >
          <.icon name="hero-trash" class="hl-icon size-4" />
        </button>
      </:action>
    </.table_well>
    """
  end

  # The last column says what the chosen exposure actually MEANS for this port — the host
  # binding it takes, the hostnames that reach it, or the fact that nothing does. Without
  # it "Proxied" is a word with no consequence attached.
  defp port_detail(%{port: %{"exposure" => "host"}} = assigns) do
    ~H"""
    <span :if={@form.namespace == "host"} class="hl-mono">the host's own port — nothing mapped</span>
    <div :if={@form.namespace != "host" && @editing} class="hl-row flex-nowrap">
      <input
        type="text"
        name={"settings[ports][#{@idx}][external]"}
        value={@port["external"]}
        placeholder={@port["internal"]}
        aria-label="Host port"
        class="hl-input hl-mono w-24"
      />
      <input
        type="text"
        name={"settings[ports][#{@idx}][host_ip]"}
        value={@port["host_ip"]}
        placeholder="all interfaces"
        aria-label="Interface"
        title="Publish on one interface only, e.g. 127.0.0.1. Blank means all interfaces."
        class="hl-input hl-mono w-32"
      />
    </div>
    <span :if={@form.namespace != "host" && !@editing} class="hl-mono">
      {@port["host_ip"] || "0.0.0.0"}:{blank(@port["external"], @port["internal"])}
    </span>
    """
  end

  defp port_detail(%{port: %{"exposure" => "proxy"}} = assigns) do
    assigns =
      assign(
        assigns,
        :hits,
        Enum.filter(
          SettingsForm.live_routes(assigns.form),
          &(to_string(&1["port"]) == to_string(assigns.port["internal"]))
        )
      )

    ~H"""
    <span :if={@hits != []} class="hl-mono">
      {Enum.map_join(@hits, ", ", &"#{&1["host"]}#{blank(&1["path_prefix"], "/")}")}
    </span>
    <.state :if={@hits == []} tone="warning">no route points here yet</.state>
    """
  end

  defp port_detail(assigns) do
    ~H"""
    <span :if={@form.namespace == "donor"} class="hl-mono">
      reachable inside the shared namespace on localhost:{@port["internal"]}
    </span>
    <span :if={@form.namespace != "donor"}>container network only</span>
    """
  end

  defp routes_well(assigns) do
    ~H"""
    <.table_well
      id="settings-routes"
      rows={Enum.with_index(@form.routes)}
      row_id={fn {_route, idx} -> "settings-route-#{idx}" end}
    >
      <:col :let={{route, idx}} label="Host">
        <input
          :if={@editing}
          type="text"
          name={"settings[routes][#{idx}][host]"}
          value={route["host"]}
          placeholder={"#{@deployment.app_template.slug}.yourdomain.com"}
          aria-label="Host"
          class="hl-input hl-mono"
        />
        <span :if={!@editing} class="hl-mono">{route["host"]}</span>
      </:col>
      <:col :let={{route, idx}} label="Path">
        <%!-- The primary row IS the whole-host router; Traefik has no way to express a
              primary that serves only a path, so this cell states the fact rather than
              offering an input the save would have to ignore. --%>
        <span :if={route["primary"]} class="hl-mono">/</span>
        <input
          :if={@editing && !route["primary"]}
          type="text"
          name={"settings[routes][#{idx}][path_prefix]"}
          value={route["path_prefix"]}
          placeholder="/.well-known/matrix"
          aria-label="Path prefix"
          class="hl-input hl-mono"
        />
        <span :if={!@editing && !route["primary"]} class="hl-mono">
          {blank(route["path_prefix"], "/")}
        </span>
      </:col>
      <:col :let={{route, idx}} label="To port">
        <select
          :if={@editing && @form.ports != []}
          name={"settings[routes][#{idx}][port]"}
          aria-label="Backend port"
          class="hl-input hl-mono w-28"
        >
          <option
            :for={port <- @form.ports}
            value={port["internal"]}
            selected={to_string(route["port"]) == to_string(port["internal"])}
          >
            :{port["internal"]}
          </option>
        </select>
        <input
          :if={@editing && @form.ports == []}
          type="text"
          inputmode="numeric"
          name={"settings[routes][#{idx}][port]"}
          value={route["port"]}
          aria-label="Backend port"
          class="hl-input hl-mono w-28"
        />
        <span :if={!@editing} class="hl-mono">:{route["port"]}</span>
      </:col>
      <:col :let={{route, _idx}}>
        <span :if={route["primary"]}>Primary</span>
        <span :if={!route["primary"]}>
          {if same_host?(@form, route), do: "Same host", else: "Extra host"}
        </span>
      </:col>
      <:action :let={{route, idx}} :if={@editing}>
        <button
          type="button"
          phx-click="settings_remove_route"
          phx-value-index={idx}
          aria-label={"Remove route #{route["host"]}"}
          class="hl-btn hl-btn-icon"
        >
          <.icon name="hero-trash" class="hl-icon size-4" />
        </button>
      </:action>
    </.table_well>
    """
  end

  # Hostname-addressed TCP endpoints — how a database gets reached by name instead of by
  # a published host port.
  #
  # Kept separate from the routes table rather than folded into it: that table is
  # `host + path -> port`, and neither half of that fits here. There is no path, and the
  # port column means something different — the client always connects on 443, and the
  # number here is the container port behind it.
  defp tcp_routes(assigns) do
    ~H"""
    <.setting_row
      id="settings-row-tcp-routes"
      label="TCP routes"
      help="Reach a database by hostname instead of a published port: clients connect on :443 and the proxy routes by the TLS server name."
    >
      <button
        :if={@editing && @form.auth != "sso_protected"}
        id="settings-add-tcp-route"
        type="button"
        phx-click="settings_add_tcp_route"
        class="hl-btn hl-btn-sm hl-btn-secondary"
      >
        <.icon name="hero-plus-mini" class="hl-icon size-4" />Add TCP route
      </button>
      <.read_value :if={!@editing || @form.auth == "sso_protected"} id="settings-tcp-routes-count">
        {count_label(length(@form.tcp_routes), "TCP route", "TCP routes")}
      </.read_value>
      <%!-- Traefik has no forwardAuth for TCP, so the route would reach the container with
            no login. The changeset refuses this; saying so here is what stops an operator
            building a route they cannot save. --%>
      <:note :if={@form.auth == "sso_protected"}>
        Not available while authentication is SSO: a TCP route carries no login. Set
        authentication to None or LAN only to add one.
      </:note>
    </.setting_row>

    <.table_well
      :if={@form.tcp_routes != []}
      id="settings-tcp-routes"
      rows={Enum.with_index(@form.tcp_routes)}
      row_id={fn {_route, idx} -> "settings-tcp-route-#{idx}" end}
    >
      <:col :let={{route, idx}} label="Host">
        <input
          :if={@editing}
          type="text"
          name={"settings[tcp_routes][#{idx}][host]"}
          value={route["host"]}
          placeholder={"#{@deployment.app_template.slug}-db.yourdomain.com"}
          aria-label="TCP route host"
          class="hl-input hl-mono"
        />
        <span :if={!@editing} class="hl-mono">{route["host"]}</span>
      </:col>
      <:col :let={{route, idx}} label="To port">
        <input
          :if={@editing}
          type="text"
          inputmode="numeric"
          name={"settings[tcp_routes][#{idx}][port]"}
          value={route["port"]}
          aria-label="TCP backend port"
          class="hl-input hl-mono w-24"
        />
        <span :if={!@editing} class="hl-mono">:{route["port"]}</span>
      </:col>
      <:col :let={{route, idx}} label="Allowed from">
        <input
          :if={@editing}
          type="text"
          name={"settings[tcp_routes][#{idx}][source_range]"}
          value={route["source_range"]}
          placeholder={if @form.auth == "private", do: "CIDRs (required)", else: "anywhere"}
          aria-label="Allowed source CIDRs"
          class="hl-input hl-mono"
        />
        <span :if={!@editing} class="hl-mono">{blank(route["source_range"], "anywhere")}</span>
      </:col>
      <:action :let={{route, idx}} :if={@editing}>
        <button
          type="button"
          phx-click="settings_remove_tcp_route"
          phx-value-index={idx}
          aria-label={"Remove TCP route #{route["host"]}"}
          class="hl-btn hl-btn-icon"
        >
          <.icon name="hero-trash" class="hl-icon size-4" />
        </button>
      </:action>
    </.table_well>

    <%!-- The two facts that turn a correct-looking route into a support ticket. The
          sslmode one is the footgun: without TLS the client sends no server name,
          nothing matches, and the connection falls through to the HTTP routers and
          fails with "expected authentication request from server, but received H". --%>
    <div
      :if={@form.tcp_routes != []}
      id="settings-tcp-routes-help"
      class="px-6 pb-4 flex flex-col gap-2 hl-subtle"
    >
      <p>
        Clients must connect on <span class="hl-mono">:443</span>
        with <span class="hl-mono">sslmode=require</span>
        or stricter — without TLS there is no server name to route on. Traefik terminates
        TLS and forwards plaintext, so the container sees Traefik's address as the client
        on every connection.
      </p>
      <.source_range_help />
    </div>

    <.tcp_connection_strings deployment={@deployment} />
    """
  end

  # The saved routes turned into strings someone can paste.
  #
  # Read from the DEPLOYMENT rather than the form: these describe what is actually
  # reachable right now, and rendering them from unsaved edits would offer a connection
  # string for a route that does not exist yet.
  defp tcp_connection_strings(assigns) do
    assigns = assign(assigns, :connections, Connection.for_deployment(assigns.deployment))

    ~H"""
    <.setting_row
      :if={@connections != []}
      id="settings-row-connections"
      label="Connection strings"
      help="Password omitted — it's the datastore's password secret, on the Environment tab."
    >
      <code
        :for={conn <- @connections}
        class="hl-mono select-all break-all text-right text-[color:var(--ink)]"
      >
        {conn.url}
      </code>
    </.setting_row>
    """
  end

  # The networks this host is on, offered as the values to put in "Allowed from".
  #
  # Read from the interfaces rather than illustrated with a plausible-looking example: a
  # `/24` is the reflex and plenty of LANs are not one, so an example range is a value
  # that looks right and silently excludes half the network. Docker's own bridges are
  # already filtered out by `host_networks/0`, which is what keeps the list from
  # suggesting a range that would admit every container on the box.
  defp source_range_help(assigns) do
    assigns = assign(assigns, :networks, Homelab.Networking.host_networks())

    ~H"""
    <p>
      <span class="font-medium">Allowed from</span>
      blank lets anyone who can resolve the name connect. Comma-separated CIDRs are
      refused by Traefik before the container is dialled.
      <span :if={@networks != []}>
        This host is on
        <span :for={{cidr, idx} <- Enum.with_index(@networks)}>
          <span :if={idx > 0}>,</span>
          <span class="hl-mono">{cidr}</span>
        </span>
        .
      </span>
    </p>
    """
  end

  # ------------------------------------------------------------------
  # Runtime
  # ------------------------------------------------------------------

  defp runtime_group(assigns) do
    assigns = assign(assigns, :policies, @restart_policies)

    ~H"""
    <.settings_group id="settings-group-runtime" title="Runtime">
      <.setting_row
        id="settings-row-restart"
        label="Restart policy"
        help="When Docker starts the container again after it exits."
      >
        <select
          :if={@editing}
          id="settings-restart"
          name="settings[restart_policy]"
          aria-label="Restart policy"
          class="hl-input"
        >
          <option
            :for={{value, label} <- @policies}
            value={value}
            selected={@form.restart_policy == value}
          >
            {label}
          </option>
        </select>
        <.read_value :if={!@editing} id="settings-restart-value">
          {policy_label(@form.restart_policy)}
        </.read_value>
      </.setting_row>

      <.setting_row id="settings-row-replicas" label="Replicas" help="More than one needs Swarm.">
        <input
          :if={@editing}
          type="number"
          min="1"
          id="settings-replicas"
          name="settings[replicas]"
          value={@form.replicas}
          aria-label="Replicas"
          class="hl-input"
        />
        <.read_value :if={!@editing} id="settings-replicas-value">{@form.replicas}</.read_value>
      </.setting_row>

      <.argv_row
        id="settings-command"
        label="Command"
        help="Replaces the image's command. One argument per line; a value with spaces stays one argument."
        name="settings[command]"
        value={@form.command}
        catalog={@deployment.app_template.command}
        editing={@editing}
      />
      <.argv_row
        id="settings-entrypoint"
        label="Entrypoint"
        help="Replaces the image's entrypoint. One argument per line."
        name="settings[entrypoint]"
        value={@form.entrypoint}
        catalog={@deployment.app_template.entrypoint}
        editing={@editing}
      />
      <.argv_row
        id="settings-aliases"
        label="Network aliases"
        help={
          if @form.namespace == "own",
            do: "Extra names other containers on its network can reach it by. One per line.",
            else: "Refused while sharing a namespace — it has no endpoint to register a name on."
        }
        name="settings[aliases]"
        value={@form.aliases}
        catalog={@deployment.app_template.network_aliases}
        editing={@editing}
      />

      <.kernel_privileges form={@form} deployment={@deployment} editing={@editing} />
    </.settings_group>
    """
  end

  # One argument per line, and the catalog's own value is what fills the box. A field
  # that renders empty under the word "inherit" hides the one thing the operator opened
  # it to learn; splitting on spaces instead would take `--config /etc/a b.conf` apart.
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :help, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :catalog, :any, default: nil
  attr :editing, :boolean, required: true

  defp argv_row(assigns) do
    ~H"""
    <.setting_row id={"#{@id}-row"} label={@label} help={@help}>
      <textarea
        :if={@editing}
        id={@id}
        name={@name}
        rows={max(1, length(String.split(@value, "\n")))}
        aria-label={@label}
        class="hl-input hl-mono h-auto py-2 resize-y"
      >{@value}</textarea>
      <.read_value :if={!@editing} id={"#{@id}-value"} mono>
        <span class="whitespace-pre-line">{blank(@value, "Not set")}</span>
      </.read_value>
      <:note :if={@editing && catalog_words(@catalog) not in ["", @value]}>
        <span class="whitespace-pre-line">
          The catalog sets <span class="hl-mono">{catalog_words(@catalog)}</span>
        </span>
      </:note>
    </.setting_row>
    """
  end

  # Every capability Docker accepts, with the ones that are on ticked. The field used to
  # be free text behind an "inherit" toggle, which meant the operator could neither see
  # what the container already had nor discover what it could be given without leaving
  # the page — and a typo read exactly like a capability that was never added.
  defp kernel_privileges(assigns) do
    form = assigns.form

    assigns =
      assigns
      |> assign(:capabilities, RuntimeSpec.capabilities())
      |> assign(
        :count,
        length(form.caps_add) + length(form.caps_drop) + length(form.devices) +
          length(form.sysctls)
      )
      |> assign(:summary, kernel_summary(form))

    ~H"""
    <.setting_row
      id="settings-row-kernel"
      label="Kernel privileges"
      help="Capabilities, devices and sysctls beyond Docker's defaults. Privileged ones reach past the container."
    >
      <button
        :if={@editing}
        id="settings-kernel-toggle"
        type="button"
        class="hl-btn hl-btn-sm hl-btn-secondary"
        aria-controls="settings-kernel-panel"
        phx-click={JS.toggle(to: "#settings-kernel-panel")}
      >
        Change
      </button>
      <:note>{@summary}</:note>
    </.setting_row>

    <div
      :if={@editing || @count > 0}
      id="settings-kernel-panel"
      class={["px-6 pb-4 flex flex-col gap-4", @editing && @count == 0 && "hidden"]}
    >
      <p :if={@editing} class="hl-subtle">
        What this container may ask the host kernel for. Capabilities marked privileged
        reach past the container — kernel modules, raw I/O, other processes' memory, the
        host clock. NET_ADMIN is exactly what a VPN client legitimately needs.
      </p>

      <.capability_list
        id="settings-caps-add"
        title="Capabilities added"
        name="settings[caps_add][]"
        selected={@form.caps_add}
        capabilities={@capabilities}
        catalog={@deployment.app_template.capabilities_add}
        editing={@editing}
      />

      <.capability_list
        id="settings-caps-drop"
        title="Capabilities dropped"
        name="settings[caps_drop][]"
        selected={@form.caps_drop}
        capabilities={["ALL" | @capabilities]}
        catalog={@deployment.app_template.capabilities_drop}
        editing={@editing}
      />

      <.device_rows rows={@form.devices} editing={@editing} />
      <.sysctl_rows rows={@form.sysctls} editing={@editing} />
    </div>
    """
  end

  defp kernel_summary(form) do
    parts =
      [
        form.caps_add != [] && "#{Enum.join(Enum.sort(form.caps_add), ", ")} added",
        form.caps_drop != [] && "#{Enum.join(Enum.sort(form.caps_drop), ", ")} dropped",
        form.devices != [] && count_label(length(form.devices), "device", "devices"),
        form.sysctls != [] && count_label(length(form.sysctls), "sysctl", "sysctls")
      ]
      |> Enum.filter(& &1)

    if parts == [], do: "None set", else: Enum.join(parts, " · ")
  end

  defp capability_list(assigns) do
    ~H"""
    <div id={@id} class="flex flex-col gap-2">
      <div class="hl-row">
        <span class="hl-setting-label">{@title}</span>
        <span class="hl-subtle">
          {if @selected == [], do: "none", else: Enum.join(Enum.sort(@selected), ", ")}
        </span>
      </div>

      <%!-- A checkbox group posts nothing at all when every box is cleared, which is
            indistinguishable from the control not being rendered. The sentinel is what
            makes "drop every capability the catalog adds" expressible. --%>
      <input :if={@editing} type="hidden" name={@name} value="" />

      <div :if={@editing} class="hl-row">
        <label
          :for={cap <- @capabilities}
          class={[
            "hl-tag hl-mono cursor-pointer has-[:focus-visible]:outline-2",
            cap in @selected && RuntimeSpec.privileged_capability?(cap) && "hl-warning",
            cap in @selected && !RuntimeSpec.privileged_capability?(cap) && "hl-primary"
          ]}
          title={
            if RuntimeSpec.privileged_capability?(cap),
              do: "#{cap} — privileged: reaches past the container",
              else: cap
          }
        >
          <input type="checkbox" name={@name} value={cap} checked={cap in @selected} class="sr-only" />
          {cap}
        </label>
      </div>

      <div :if={!@editing && @selected != []} class="hl-row">
        <span
          :for={cap <- Enum.sort(@selected)}
          class={["hl-tag hl-mono", RuntimeSpec.privileged_capability?(cap) && "hl-warning"]}
        >
          {cap}
        </span>
      </div>

      <p :if={@editing && catalog_caps(@catalog) != Enum.sort(@selected)} class="hl-subtle">
        The catalog sets <span class="hl-mono">
          {if catalog_caps(@catalog) == [], do: "none", else: Enum.join(catalog_caps(@catalog), ", ")}
        </span>.
      </p>
    </div>
    """
  end

  defp device_rows(assigns) do
    ~H"""
    <div id="settings-devices" class="flex flex-col gap-2">
      <div class="hl-row justify-between">
        <span class="hl-setting-label">Devices</span>
        <button
          :if={@editing}
          id="settings-add-device"
          type="button"
          phx-click="settings_add_device"
          class="hl-btn hl-btn-sm hl-btn-secondary"
        >
          <.icon name="hero-plus-mini" class="hl-icon size-4" />Add device
        </button>
      </div>
      <p :if={@rows == []} class="hl-subtle">None</p>
      <div :for={{row, idx} <- Enum.with_index(@rows)} class="hl-row flex-nowrap">
        <input
          :if={@editing}
          type="text"
          name={"settings[devices][#{idx}][host_path]"}
          value={row["host_path"]}
          placeholder="/dev/net/tun"
          aria-label="Host path"
          class="hl-input hl-mono"
        />
        <span :if={@editing} class="hl-subtle">→</span>
        <input
          :if={@editing}
          type="text"
          name={"settings[devices][#{idx}][container_path]"}
          value={row["container_path"]}
          placeholder="/dev/net/tun"
          aria-label="Container path"
          class="hl-input hl-mono"
        />
        <input
          :if={@editing}
          type="text"
          name={"settings[devices][#{idx}][permissions]"}
          value={row["permissions"]}
          placeholder="rwm"
          aria-label="Permissions"
          class="hl-input hl-mono w-20"
        />
        <button
          :if={@editing}
          type="button"
          phx-click="settings_remove_device"
          phx-value-index={idx}
          aria-label="Remove device"
          class="hl-btn hl-btn-icon"
        >
          <.icon name="hero-trash" class="hl-icon size-4" />
        </button>
        <span :if={!@editing} class="hl-mono">
          {row["host_path"]}:{row["container_path"]}:{row["permissions"]}
        </span>
      </div>
    </div>
    """
  end

  defp sysctl_rows(assigns) do
    ~H"""
    <div id="settings-sysctls" class="flex flex-col gap-2">
      <div class="hl-row justify-between">
        <span class="hl-setting-label">Sysctls</span>
        <button
          :if={@editing}
          id="settings-add-sysctl"
          type="button"
          phx-click="settings_add_sysctl"
          class="hl-btn hl-btn-sm hl-btn-secondary"
        >
          <.icon name="hero-plus-mini" class="hl-icon size-4" />Add sysctl
        </button>
      </div>
      <p :if={@rows == []} class="hl-subtle">None</p>
      <div :for={{row, idx} <- Enum.with_index(@rows)} class="hl-row flex-nowrap">
        <input
          :if={@editing}
          type="text"
          name={"settings[sysctls][#{idx}][key]"}
          value={row["key"]}
          placeholder="net.ipv4.ip_forward"
          aria-label="Sysctl key"
          class="hl-input hl-mono"
        />
        <span :if={@editing} class="hl-subtle">=</span>
        <input
          :if={@editing}
          type="text"
          name={"settings[sysctls][#{idx}][value]"}
          value={row["value"]}
          placeholder="1"
          aria-label="Sysctl value"
          class="hl-input hl-mono w-28"
        />
        <button
          :if={@editing}
          type="button"
          phx-click="settings_remove_sysctl"
          phx-value-index={idx}
          aria-label="Remove sysctl"
          class="hl-btn hl-btn-icon"
        >
          <.icon name="hero-trash" class="hl-icon size-4" />
        </button>
        <span :if={!@editing} class="hl-mono">{row["key"]}={row["value"]}</span>
      </div>
    </div>
    """
  end

  # ------------------------------------------------------------------
  # Resources
  # ------------------------------------------------------------------

  defp resources_group(assigns) do
    ~H"""
    <.settings_group id="settings-group-resources" title="Resources">
      <.setting_row
        id="settings-row-memory"
        label="Memory limit (MB)"
        help="If the app goes over, the kernel stops it and the restart policy starts it again."
      >
        <input
          :if={@editing}
          type="number"
          min="1"
          id="settings-memory"
          name="settings[memory_mb]"
          value={@form.memory_mb}
          aria-label="Memory limit (MB)"
          class="hl-input"
        />
        <.read_value :if={!@editing} id="settings-memory-value">
          {blank(@form.memory_mb, "Unlimited")}
        </.read_value>
        <:note :if={@editing && @form.memory_mb != @base.memory_mb}>
          Was {blank(@base.memory_mb, "unlimited")}
        </:note>
      </.setting_row>

      <.setting_row
        id="settings-row-cpu"
        label="CPU shares"
        help="A weight, not a cap: when the host's CPUs are busy, 1024 is an even share and 512 is half."
      >
        <input
          :if={@editing}
          type="number"
          min="1"
          id="settings-cpu"
          name="settings[cpu_shares]"
          value={@form.cpu_shares}
          aria-label="CPU shares"
          class="hl-input"
        />
        <.read_value :if={!@editing} id="settings-cpu-value">
          {blank(@form.cpu_shares, "Docker's default")}
        </.read_value>
        <:note :if={@editing && @form.cpu_shares != @base.cpu_shares}>
          Was {blank(@base.cpu_shares, "Docker's default")}
        </:note>
      </.setting_row>

      <.setting_row
        id="settings-row-gpu"
        label="GPU"
        help="Reserves a GPU in the container, such as for hardware transcoding."
      >
        <select
          :if={@editing}
          id="settings-gpu"
          name="settings[gpu_vendor]"
          aria-label="GPU"
          class="hl-input"
        >
          <option value="" selected={@form.gpu_vendor in [nil, ""]}>None</option>
          <option value="nvidia" selected={@form.gpu_vendor == "nvidia"}>NVIDIA</option>
          <option value="amd" selected={@form.gpu_vendor == "amd"}>AMD (ROCm)</option>
        </select>
        <.read_value :if={!@editing} id="settings-gpu-value">
          {gpu_label(@form.gpu_vendor)}
        </.read_value>
      </.setting_row>

      <.gpu_detail
        :if={@form.gpu_vendor in ["nvidia", "amd"]}
        form={@form}
        editing={@editing}
        kinds={@gpu_kinds}
      />
    </.settings_group>
    """
  end

  defp gpu_detail(assigns) do
    ~H"""
    <.setting_row id="settings-row-gpu-count" label="GPUs to reserve">
      <input
        :if={@editing}
        type="number"
        min="1"
        id="settings-gpu-count"
        name="settings[gpu_count]"
        value={@form.gpu_count}
        aria-label="GPUs to reserve"
        class="hl-input"
      />
      <.read_value :if={!@editing} id="settings-gpu-count-value">
        {blank(@form.gpu_count, "1")}
      </.read_value>
    </.setting_row>

    <.setting_row id="settings-row-gpu-devices" label="GPU devices" help="Blank means all of them.">
      <input
        :if={@editing}
        type="text"
        id="settings-gpu-devices"
        name="settings[gpu_devices]"
        value={@form.gpu_devices}
        aria-label="GPU devices"
        class="hl-input hl-mono"
      />
      <.read_value :if={!@editing} id="settings-gpu-devices-value" mono>
        {blank(@form.gpu_devices, "all")}
      </.read_value>
    </.setting_row>

    <.setting_row
      :if={@kinds != :not_swarm}
      id="settings-row-gpu-kind"
      label="Swarm resource kind"
      help="The generic resource a node declares for its GPU."
    >
      <input
        :if={@editing}
        type="text"
        id="settings-gpu-kind"
        name="settings[gpu_kind]"
        value={@form.gpu_kind}
        list="gpu-kinds"
        placeholder={GpuSpec.default_kind(@form.gpu_vendor)}
        aria-label="Swarm resource kind"
        class="hl-input hl-mono"
      />
      <datalist :if={@editing} id="gpu-kinds">
        <option :for={kind <- advertised(@kinds)} value={kind}></option>
      </datalist>
      <.read_value :if={!@editing} id="settings-gpu-kind-value" mono>
        {blank(@form.gpu_kind, GpuSpec.default_kind(@form.gpu_vendor))}
      </.read_value>
    </.setting_row>

    <div :if={@kinds != :not_swarm} class="px-6 pb-4 flex flex-col gap-3">
      <.notice
        :if={match?({:error, _}, @kinds)}
        id="settings-gpu-kinds-error"
        tone="error"
        title="Couldn't read GPU support from Docker"
      >
        A GPU deploy is refused until Docker answers, because a reservation no node
        advertises would leave the task pending. Check that HIAB reaches a Swarm manager,
        then edit the configuration again to read the nodes once more.
        <:details>{inspect(elem(@kinds, 1))}</:details>
      </.notice>

      <.notice id="settings-gpu-swarm" tone="info" title="Swarm cannot pass a device">
        A GPU is reachable only as a generic resource the node declares in its
        <code class="hl-mono">daemon.json</code>
        — the reservation decides which node the task lands on, and that node's default
        runtime is what puts the device in the container.
        <span :if={@kinds == {:ok, []}} id="settings-gpu-kinds-none">
          No node in this swarm currently advertises a GPU, so deploying this would leave the
          task pending forever.
        </span>
        <span :if={advertised(@kinds) != []} id="settings-gpu-kinds-advertised">
          Nodes advertise: {Enum.join(advertised(@kinds), ", ")}.
        </span>
      </.notice>
    </div>
    """
  end

  # The kinds a read of the nodes returned; nothing to offer when there was no read.
  defp advertised({:ok, kinds}), do: kinds
  defp advertised(_unread_or_failed), do: []

  # ------------------------------------------------------------------
  # Health check
  # ------------------------------------------------------------------

  # Three kinds of check, and the Docker `Test` array each one emits. The page used to
  # offer a single "health check path" field and read nothing else, so a container
  # adopted with a command check displayed as having none — and saving the page replaced
  # its real check with an HTTP probe against a port it does not serve.
  defp health_group(assigns) do
    assigns =
      assigns
      |> assign(:test, SettingsForm.health_test(assigns.form))
      |> assign(:defaults, SettingsForm.health_defaults())
      |> assign(:probe, SettingsForm.probe_port(assigns.form))
      |> assign(:modes, @health_modes)
      |> assign(:shell_forms, @health_forms)

    ~H"""
    <.settings_group id="settings-group-health" title="Health check">
      <.setting_row
        id="settings-row-health-mode"
        label="Check"
        help="How HIAB knows the app is up after a start or a restart."
      >
        <.choices
          :if={@editing}
          id="settings-health-mode"
          name="settings[health][mode]"
          label="Health check"
          options={@modes}
          selected={@form.health["mode"]}
        />
        <.read_value :if={!@editing} id="settings-health-mode-value">
          {health_mode_label(@form.health["mode"])}
        </.read_value>
        <%!-- The array the daemon is actually handed. Everything above is a way of
              writing it, and showing it is what keeps the three modes from being three
              unrelated features. --%>
        <:note>
          <span id="settings-health-test" class="hl-mono">
            <%= if @test do %>
              Emits {inspect(@test)}
            <% else %>
              Emits no Healthcheck — readiness falls back to running-and-stable
            <% end %>
          </span>
        </:note>
        <:note>
          <.state :if={ready?(@form)} id="settings-resilience" tone="success">
            Resilience gate cleared
          </.state>
          <.state :if={!ready?(@form)} id="settings-resilience" tone="warning">
            Resilience gate open — needs memory, CPU and a declared check
          </.state>
        </:note>
      </.setting_row>

      <.setting_row
        :if={@form.health["mode"] == "path"}
        id="settings-row-health-path"
        label="Path"
        help="Requested from inside the container."
      >
        <input
          :if={@editing}
          type="text"
          id="settings-health-path"
          name="settings[health][path]"
          value={@form.health["path"]}
          placeholder="/health"
          aria-label="Path"
          class="hl-input hl-mono"
        />
        <.read_value :if={!@editing} id="settings-health-path-value" mono>
          {blank(@form.health["path"], "—")}
        </.read_value>
        <:note>
          Probed as {@form.backend_scheme}://localhost:{elem(@probe, 0)}{blank(
            @form.health["path"],
            "/…"
          )} {probe_source(elem(@probe, 1))}
        </:note>
      </.setting_row>

      <%= if @form.health["mode"] == "command" do %>
        <.setting_row
          id="settings-row-health-form"
          label="Form"
          help={
            if @form.health["shell"],
              do: "Run through /bin/sh -c.",
              else: "Argv straight to exec — no shell, no word splitting."
          }
        >
          <.choices
            :if={@editing}
            id="settings-health-shell"
            name="settings[health][shell]"
            label="Form"
            options={@shell_forms}
            selected={to_string(@form.health["shell"])}
          />
          <.read_value :if={!@editing} id="settings-health-shell-value">
            {if @form.health["shell"], do: "Shell", else: "Exec"}
          </.read_value>
        </.setting_row>

        <.setting_row
          :if={@form.health["shell"]}
          id="settings-row-health-command"
          label="Command"
          help="A non-zero exit is unhealthy."
        >
          <input
            :if={@editing}
            type="text"
            id="settings-health-command"
            name="settings[health][command]"
            value={@form.health["command"]}
            placeholder="curl -fsS http://localhost:8080/up"
            aria-label="Health check command"
            class="hl-input hl-mono"
          />
          <.read_value :if={!@editing} id="settings-health-command-value" mono>
            {blank(@form.health["command"], "—")}
          </.read_value>
        </.setting_row>

        <.setting_row
          :if={!@form.health["shell"]}
          id="settings-row-health-args"
          label="Arguments"
          help="A non-zero exit is unhealthy."
        >
          <div
            :for={{arg, idx} <- Enum.with_index(@form.health["args"])}
            class="hl-row flex-nowrap w-full justify-end"
          >
            <span class="hl-mono hl-subtle">{idx}</span>
            <input
              :if={@editing}
              type="text"
              name={"settings[health][args][#{idx}]"}
              value={arg}
              placeholder={if idx == 0, do: "/usr/bin/healthcheck", else: "argument"}
              aria-label={"Argument #{idx}"}
              class="hl-input hl-mono"
            />
            <span :if={!@editing} class="hl-mono">{arg}</span>
            <button
              :if={@editing && length(@form.health["args"]) > 1}
              type="button"
              phx-click="settings_remove_health_arg"
              phx-value-index={idx}
              aria-label={"Remove argument #{idx}"}
              class="hl-btn hl-btn-icon"
            >
              <.icon name="hero-trash" class="hl-icon size-4" />
            </button>
          </div>
          <button
            :if={@editing}
            id="settings-add-health-arg"
            type="button"
            phx-click="settings_add_health_arg"
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            <.icon name="hero-plus-mini" class="hl-icon size-4" />Add argument
          </button>
        </.setting_row>
      <% end %>

      <div :if={@form.health["mode"] == "none"} class="px-6 pb-4">
        <.notice id="settings-health-none" tone="info" title="No check declared">
          Readiness falls back to a running-and-stable window. The gate stays open.
        </.notice>
      </div>

      <.setting_row
        :if={@form.health["mode"] != "none"}
        id="settings-row-health-timing"
        label="Timing"
        help="Start period is the grace after a start before a failure counts. Blank uses the default."
      >
        <div class="grid grid-cols-2 gap-3 w-full max-w-[300px]">
          <label
            :for={{field, label} <- health_timing_fields()}
            for={"settings-health-#{field}"}
            class="hl-field"
          >
            {label}
            <input
              :if={@editing}
              type="number"
              min="1"
              id={"settings-health-#{field}"}
              name={"settings[health][#{field}]"}
              value={@form.health[field]}
              placeholder={to_string(@defaults[field])}
              class="hl-input"
            />
            <span
              :if={!@editing}
              id={"settings-health-#{field}-value"}
              class="text-sm text-[color:var(--ink)]"
            >
              {blank(@form.health[field], to_string(@defaults[field]))}
            </span>
          </label>
        </div>
      </.setting_row>

      <div :if={@findings != []} id="settings-health-findings" class="px-6 pb-4 flex flex-col gap-2">
        <.findings list={@findings} />
      </div>
    </.settings_group>
    """
  end

  defp health_timing_fields do
    [
      {"interval", "Interval (s)"},
      {"timeout", "Timeout (s)"},
      {"retries", "Retries"},
      {"start_period", "Start period (s)"}
    ]
  end

  # ------------------------------------------------------------------
  # Danger
  # ------------------------------------------------------------------

  defp danger_group(assigns) do
    ~H"""
    <.settings_group id="settings-group-danger" title="Danger" danger>
      <.setting_row
        id="settings-row-delete"
        label={"Delete #{@deployment.app_template.name}"}
        help="Removes the container and this configuration. Its volumes are kept and stay on the Storage page."
      >
        <button
          id="settings-delete"
          type="button"
          class="hl-btn hl-btn-danger"
          phx-click="delete"
          data-confirm={"Delete #{@deployment.app_template.name}? The container and this configuration are removed; its volumes are kept."}
        >
          Delete app…
        </button>
      </.setting_row>
    </.settings_group>
    """
  end

  # ------------------------------------------------------------------
  # Review dialog
  # ------------------------------------------------------------------

  defp review_dialog(assigns) do
    ~H"""
    <.dialog
      id="settings-review"
      icon="hero-arrow-path"
      title={"Recreate #{@deployment.app_template.name}?"}
      sub="The container stops and starts again with this configuration. Data in volumes is left in place."
      on_cancel="settings_close_review"
    >
      <div id="settings-review-rows" class="flex flex-col">
        <div
          :for={row <- @rows}
          class="grid grid-cols-[9.5rem_minmax(0,1fr)] gap-3 py-2 border-b border-[var(--line)] last:border-b-0"
        >
          <span class="hl-muted">{row.label}</span>
          <span class="hl-mono break-words">
            <span class="hl-subtle line-through">{blank(row.was, "—")}</span>
            <span class="hl-subtle px-1.5">→</span>
            <span class="text-[color:var(--ink)]">{blank(row.now, "—")}</span>
          </span>
        </div>
      </div>
      <:actions>
        <button
          id="settings-review-cancel"
          type="button"
          class="hl-btn"
          phx-click="settings_close_review"
        >
          Cancel
        </button>
        <button
          id="settings-review-confirm"
          type="button"
          class="hl-btn hl-btn-primary"
          phx-click="save_settings"
        >
          Recreate now
        </button>
      </:actions>
    </.dialog>
    """
  end

  # ------------------------------------------------------------------
  # Shared bits
  # ------------------------------------------------------------------

  # A value in the read view, where the editor puts its control.
  attr :id, :string, default: nil
  attr :mono, :boolean, default: false
  slot :inner_block, required: true

  defp read_value(assigns) do
    ~H"""
    <span id={@id} class={["text-right break-all text-[color:var(--ink)]", @mono && "hl-mono"]}>
      {render_slot(@inner_block)}
    </span>
    """
  end

  # One-of choices as a row of buttons, the selected one filled. Each is a radio input
  # inside its label, so the choice is posted with the form like any other field.
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true
  attr :selected, :string, default: nil

  defp choices(assigns) do
    ~H"""
    <div id={@id} class="hl-row flex-nowrap justify-end" role="radiogroup" aria-label={@label}>
      <label
        :for={{value, text} <- @options}
        class={[
          "hl-btn hl-btn-sm hl-btn-secondary has-[:focus-visible]:outline-2",
          @selected == value && "hl-primary"
        ]}
      >
        <input type="radio" name={@name} value={value} checked={@selected == value} class="sr-only" />
        {text}
      </label>
    </div>
    """
  end

  # A switch that posts with the form. `<.switch>` is a button driven by its own event;
  # this one is a checkbox, so the value round-trips through `settings_changed` and the
  # save like every other field. The hidden input is what posts "off".
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, required: true
  attr :label, :string, required: true

  defp form_switch(assigns) do
    ~H"""
    <label class="inline-flex cursor-pointer has-[:focus-visible]:outline-2">
      <input type="hidden" name={@name} value="false" />
      <input
        type="checkbox"
        id={@id}
        name={@name}
        value="true"
        role="switch"
        checked={@checked}
        aria-label={@label}
        class="sr-only"
      />
      <span class="hl-switch" aria-checked={to_string(@checked)} aria-hidden="true"></span>
    </label>
    """
  end

  attr :list, :list, required: true

  defp findings(assigns) do
    ~H"""
    <.notice :for={finding <- @list} tone={finding_tone(finding.severity)} title={finding.key}>
      {finding.text}
    </.notice>
    """
  end

  # A severity is a promise about what the save will do, so it gets its own tone: an
  # operator who cannot tell a refusal from a note has to read all four.
  defp finding_tone(:refuse), do: "error"
  defp finding_tone(:drop), do: "warning"
  defp finding_tone(:broken), do: "warning"
  defp finding_tone(:note), do: "info"

  defp port_exposure_label("proxy"), do: "Proxied"
  defp port_exposure_label("host"), do: "Published on host"
  defp port_exposure_label(_internal), do: "Internal"

  defp exposure_label("host_network"), do: "Host network"
  defp exposure_label("host"), do: "Host ports"
  defp exposure_label("service"), do: "Internal only"
  defp exposure_label("sso_protected"), do: "Reverse proxy · SSO"
  defp exposure_label("private"), do: "Reverse proxy · LAN only"
  defp exposure_label(_public), do: "Reverse proxy"

  # A value outside the choices can only arrive in posted params; it is shown as posted,
  # and the save's changeset is what refuses it.
  defp auth_label(value) do
    case List.keyfind(@auth_choices, value, 0) do
      {_value, label} -> label
      nil -> to_string(value)
    end
  end

  defp auth_word(%{auth: "private"}), do: "The IP allowlist"
  defp auth_word(_form), do: "SSO"

  defp health_mode_label(mode) do
    case List.keyfind(@health_modes, mode, 0) do
      {_value, label} -> label
      nil -> to_string(mode)
    end
  end

  defp namespace_label(%{namespace: "own"}, _candidates), do: "Its own network"
  defp namespace_label(%{namespace: "host"}, _candidates), do: "The host's network"

  defp namespace_label(%{donor_id: id}, candidates),
    do: "Through #{donor_name(candidates, id)}"

  defp donor_name(candidates, id) do
    case Enum.find(candidates, &(to_string(&1.id) == to_string(id))) do
      nil -> "another container"
      candidate -> candidate.app_template.name
    end
  end

  defp policy_label(value) do
    case List.keyfind(@restart_policies, value, 0) do
      {_value, label} -> label
      nil -> to_string(value)
    end
  end

  defp gpu_label("nvidia"), do: "NVIDIA"
  defp gpu_label("amd"), do: "AMD (ROCm)"
  defp gpu_label(_none), do: "None"

  defp probe_source(:route), do: "— the port the proxy forwards to."
  defp probe_source(:guess), do: "— inferred; no route names a port."
  defp probe_source(:fallback), do: "— no TCP port declared, fell back to 80."

  defp ready?(form) do
    present?(form.memory_mb) and present?(form.cpu_shares) and SettingsForm.declares_health?(form)
  end

  defp same_host?(form, route) do
    case SettingsForm.live_routes(form) do
      [primary | _rest] -> primary["host"] == route["host"]
      [] -> false
    end
  end

  defp tagged?(image, tag), do: String.ends_with?(to_string(image), ":#{tag}")

  defp count_label(0, _one, many), do: "No #{many}"
  defp count_label(1, one, _many), do: "1 #{one}"
  defp count_label(n, _one, many), do: "#{n} #{many}"

  defp catalog_words(nil), do: ""
  defp catalog_words(words) when is_list(words), do: Enum.join(words, "\n")
  defp catalog_words(value), do: to_string(value)

  defp catalog_caps(caps), do: caps |> RuntimeSpec.parse_capabilities() |> Enum.sort()

  defp format_ports([]), do: "no known ports"
  defp format_ports(ports), do: Enum.map_join(ports, ", ", &to_string/1)

  defp upcase(value), do: value |> to_string() |> String.upcase()

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp blank(value, fallback) do
    if present?(to_string(value || "")), do: value, else: fallback
  end
end
