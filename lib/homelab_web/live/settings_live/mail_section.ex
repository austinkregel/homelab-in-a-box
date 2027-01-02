defmodule HomelabWeb.SettingsLive.MailSection do
  @moduledoc """
  The Mail section of Settings: how the mail server is, what to enter in an app, its
  accounts and DNS records, and removing it.

  `load/0` reads what is quick to read. `checked/1` asks Docker and the DNS provider, which
  the page does in a task.
  """
  use HomelabWeb, :html

  import HomelabWeb.LocalTime

  alias Homelab.{Backups, Stalwart}
  alias Homelab.Deployments.{Release, Releases}
  alias Homelab.Stalwart.{Accounts, Password, Records, Roles, Server}

  # What each record is for, to say which one is missing.
  @uses %{
    "@" => "mail to the domain",
    "_submission._tcp" => "outgoing mail with STARTTLS",
    "_submissions._tcp" => "outgoing mail",
    "_imaps._tcp" => "incoming mail",
    "_caldavs._tcp" => "calendars",
    "_carddavs._tcp" => "contacts"
  }

  @typedoc """
    * `server` - the mail server, or nil
    * `schedule` - when it is backed up, or nil
    * `backup` - its last backup that has ended, or nil
    * `provider` - what the internal DNS provider is called, or nil
    * `releasing?` - whether a release of it runs
    * `failure` - why its last release failed, or nil
  """
  @type state :: map()

  @spec load() :: state()
  def load do
    case Stalwart.server() do
      nil ->
        %{
          server: nil,
          schedule: nil,
          backup: nil,
          provider: nil,
          releasing?: false,
          failure: nil
        }

      %Server{deployment_id: id} = server ->
        release = Releases.driving_release(id)

        %{
          server: server,
          releasing?: release != nil and not Release.terminal?(release),
          failure: release && release.error_message,
          schedule: Backups.get_schedule(id),
          backup:
            id
            |> Backups.list_backup_jobs_for_deployment()
            |> Enum.find(&(&1.status in [:completed, :failed])),
          provider: Records.provider()
        }
    end
  end

  @doc "How the server's container is, and which of its DNS records are published."
  @spec checked(Server.t()) :: map()
  def checked(server) do
    %{
      state: Stalwart.state(server),
      records: Records.published(server),
      at: DateTime.utc_now()
    }
  end

  @doc "The catch-all account as the save bar compares it, or nil while it is not known."
  @spec catch_all({:ok, Accounts.t()} | {:error, term()} | nil) :: String.t() | nil
  def catch_all({:ok, %{catch_all: address}}), do: address
  def catch_all(_), do: nil

  attr :state, :map, required: true, doc: "what `load/0` returned"
  attr :checked, :map, default: nil, doc: "what `checked/1` returned, nil until it has"
  attr :accounts, :any, default: nil, doc: "what `Accounts.read/1` returned, nil until it has"
  attr :catch_all, :string, default: nil, doc: "the choice as the form shows it"
  attr :now, DateTime, required: true
  attr :revealed, :any, required: true, doc: "the passwords that are shown, by account"
  attr :publishing?, :boolean, required: true
  attr :removing, :atom, required: true, doc: "nil, :asking or :removing"

  def section(%{state: %{server: nil}} = assigns) do
    ~H"""
    <div id="mail-section" class="hl-settings">
      <.empty_state id="mail-empty" icon="hero-envelope" title="No mail server">
        Stalwart keeps mail, calendars and contacts inside your network.
        <.link id="mail-install" navigate={~p"/catalog?install=stalwart"}>Install it</.link>
      </.empty_state>
    </div>
    """
  end

  # The certificate is copied near the end of the install. An install that fails takes the
  # server with it, unless undoing it fails too.
  def section(%{state: %{server: %{certificate_expires_at: nil}, releasing?: false}} = assigns) do
    assigns = assign(assigns, :provider, assigns.state.provider || "your DNS provider")

    ~H"""
    <div id="mail-section" class="hl-settings">
      <.notice id="mail-not-installed" tone="error" title="Stalwart was not installed">
        Its install failed, and HIAB could not undo it. Remove it, or redeploy it from its own
        page to go on with the install.
        <.link
          id="mail-release"
          navigate={~p"/deployments/#{@state.server.deployment_id}?tab=releases"}
          class="underline"
        >
          Open its release
        </.link>
        <:details :if={@state.failure}>{@state.failure}</:details>
      </.notice>
      <.remove_stalwart
        removing={@removing}
        provider={@provider}
        kept="Its volumes stay in Storage until you delete them there."
        sub={"It takes no mail for #{@state.server.domain} yet."}
      >
        Its volumes stay in Storage. Delete them there before you install Stalwart in this space
        again.
      </.remove_stalwart>
    </div>
    """
  end

  def section(%{state: %{server: %{certificate_expires_at: nil}}} = assigns) do
    ~H"""
    <div id="mail-section" class="hl-settings">
      <.empty_state id="mail-installing" icon="hero-envelope" title="Stalwart is being installed">
        What to enter in an app is here when it is done.
        <.link
          id="mail-release"
          navigate={~p"/deployments/#{@state.server.deployment_id}?tab=releases"}
        >
          Open its release
        </.link>
      </.empty_state>
    </div>
    """
  end

  def section(assigns) do
    assigns =
      assign(assigns,
        server: assigns.state.server,
        host: assigns.state.server.deployment.domain,
        provider: assigns.state.provider || "your DNS provider"
      )

    ~H"""
    <div id="mail-section" class="hl-settings">
      <.notice
        :if={@server.certificate_error}
        id="mail-certificate-error"
        tone="error"
        title="The certificate was not renewed"
      >
        HIAB tries again every day. {@server.certificate_error}
      </.notice>
      <.notice
        :if={other_name?(@server) and not @state.releasing?}
        id="mail-certificate-other"
        tone="error"
        title="The certificate is for another address"
      >
        Stalwart has the one for {@server.certificate_name}, and its address is {@host}. Mail apps
        refuse that. Redeploy Stalwart to give it the right one.
        <.link
          id="mail-open-app"
          navigate={~p"/deployments/#{@server.deployment_id}"}
          class="underline"
        >
          Open its page
        </.link>
      </.notice>
      <.notice
        :if={@server.exemption_error}
        id="mail-exemption-error"
        tone="warning"
        title="One app can get every app blocked"
      >
        Stalwart sees the apps on this machine at one address, and HIAB could not tell it to never
        block that one. After too many wrong passwords or refused recipients from one app, it
        refuses all of them for an hour. HIAB tries again every 10 minutes.
        <:details>{@server.exemption_error}</:details>
      </.notice>
      <.notice
        :if={error = records_error(@checked)}
        id="mail-records-error"
        tone="error"
        title="The DNS records could not be checked"
      >
        {error}
      </.notice>

      <.settings_group id="mail-server" title="Mail server">
        <.server_row server={@server} host={@host} checked={@checked} now={@now} />
        <.certificate_row server={@server} />
        <.records_row
          checked={@checked}
          provider={@provider}
          now={@now}
          publishing?={@publishing?}
        />
        <.backup_row state={@state} />
      </.settings_group>

      <.settings_group
        id="mail-connect"
        title="Connect an app"
        description="Apps that look settings up themselves need only the address and password."
      >
        <.address_row
          id="mail-imap"
          label="Incoming mail"
          help="IMAP with TLS"
          copy="Copy the IMAP address"
          value={"#{@host}:993"}
        />
        <.address_row
          id="mail-smtp"
          label="Outgoing mail"
          help="SMTP with TLS. Port 587 takes STARTTLS."
          copy="Copy the SMTP address"
          value={"#{@host}:465"}
        />
        <.address_row
          id="mail-dav"
          label="Calendars and contacts"
          help="CalDAV and CardDAV"
          copy="Copy the CalDAV and CardDAV address"
          value={"https://#{@host}"}
        />
      </.settings_group>

      <.settings_group id="mail-accounts" title="Accounts" description="Add more in the web admin.">
        <.catch_all_row accounts={@accounts} catch_all={@catch_all} server={@server} />
        <.password_row
          server={@server}
          account={@server.inbox}
          label="Inbox password"
          help={"For #{Server.address(@server, @server.inbox)}"}
          revealed={@revealed}
        />
        <.password_row
          server={@server}
          account={Server.admin()}
          label="Administrator password"
          help={"For #{Server.address(@server, Server.admin())}, to sign in to the web admin"}
          revealed={@revealed}
        />
      </.settings_group>

      <.settings_group
        id="mail-records"
        title="DNS records"
        description={
          "On your network only. The public records of #{@server.domain} are not changed."
        }
      >
        <.table_well
          id="mail-records-table"
          rows={records(@checked, @host)}
          row_id={fn {%{name: name}, _} -> "mail-record-#{String.trim_leading(name, "_")}" end}
        >
          <:col :let={{record, _}} label="Type">{record.type}</:col>
          <:col :let={{record, _}} label="Name" mono>
            {if record.name == "@", do: @server.domain, else: record.name}
          </:col>
          <:col :let={{record, _}} label="Points at" mono>
            {record.value}{record[:port] && ":#{record.port}"}
          </:col>
          <:col :let={{_, published?}} label={"In #{@provider}"}>
            <.published published?={published?} />
          </:col>
        </.table_well>
      </.settings_group>

      <.settings_group id="mail-inside" title="Kept inside your network">
        <.setting_row
          id="mail-other-domains"
          label="Recipients at other domains"
          help="Refused while the app is sending, so nothing waits in a queue."
        >
          <span>Refused</span>
        </.setting_row>
        <.setting_row
          id="mail-spam-filter"
          label="Spam filter"
          help="It looks senders up on the internet."
        >
          <span>Off</span>
        </.setting_row>
      </.settings_group>

      <.remove_stalwart
        removing={@removing}
        provider={@provider}
        kept="The mail stays in Storage until you delete it there."
        sub={"Nothing on your network takes mail for #{@server.domain} after this."}
      >
        Its accounts and their mail stay in Storage. HIAB forgets the two passwords it made, so
        copy them first if you want to read that mail again.
      </.remove_stalwart>
    </div>
    """
  end

  attr :removing, :atom, required: true
  attr :provider, :string, required: true
  attr :kept, :string, required: true
  attr :sub, :string, required: true
  slot :inner_block, required: true, doc: "what the dialog says stays"

  defp remove_stalwart(assigns) do
    ~H"""
    <.settings_group id="mail-danger" title="Danger" danger>
      <.setting_row
        id="mail-remove-row"
        label="Remove Stalwart"
        help={
          "Deletes its DNS records, then the app. If #{@provider} refuses, nothing is removed. " <>
            @kept
        }
      >
        <button
          id="mail-remove"
          type="button"
          class="hl-btn hl-btn-danger"
          phx-click="ask_remove_mail"
          disabled={@removing == :removing}
        >
          {if @removing == :removing, do: "Removing…", else: "Remove Stalwart…"}
        </button>
      </.setting_row>
    </.settings_group>

    <.dialog
      :if={@removing == :asking}
      id="remove-mail-dialog"
      icon="hero-trash"
      title="Remove Stalwart?"
      sub={@sub}
      on_cancel="cancel_remove_mail"
    >
      <p class="hl-muted">{render_slot(@inner_block)}</p>
      <:actions>
        <button
          id="remove-mail-cancel"
          type="button"
          class="hl-btn"
          phx-click="cancel_remove_mail"
        >
          Keep it
        </button>
        <button
          id="remove-mail-confirm"
          type="button"
          class="hl-btn hl-btn-confirm"
          phx-click="remove_mail"
        >
          Remove Stalwart
        </button>
      </:actions>
    </.dialog>
    """
  end

  # -- the mail server --

  @row_style "padding: var(--space-3) var(--space-6)"

  attr :server, :map, required: true
  attr :host, :string, required: true
  attr :checked, :map, default: nil
  attr :now, DateTime, required: true

  defp server_row(assigns) do
    assigns = assign(assigns, [style: @row_style] ++ server_status(assigns.checked))

    ~H"""
    <.list_item
      id="mail-server-row"
      tone={@tone}
      status={@status}
      status_icon={if @tone == "info", do: "hero-arrow-path-mini"}
      style={@style}
    >
      <:title>Stalwart {Roles.version()}</:title>
      <:sub>
        {if @tone in ["warning", "error"], do: "#{@status} · in", else: "In"}
        {@server.deployment.tenant.name} · <span class="hl-mono">{@host}</span>
      </:sub>
      <:meta>{checked_at(@checked, @now)}</:meta>
      <:actions>
        <a
          id="mail-web-admin"
          href={"https://#{@host}/admin/"}
          target="_blank"
          rel="noopener"
          class="hl-btn hl-btn-sm hl-btn-secondary"
        >
          Open web admin
        </a>
      </:actions>
    </.list_item>
    """
  end

  defp server_status(nil), do: [tone: "faint", status: "Checking"]
  defp server_status(%{state: {:ok, "healthy"}}), do: [tone: "success", status: "Running"]
  defp server_status(%{state: {:ok, "starting"}}), do: [tone: "info", status: "Starting"]
  defp server_status(%{state: {:ok, "unhealthy"}}), do: [tone: "error", status: "Unhealthy"]

  defp server_status(%{state: {:ok, state}}),
    do: [tone: "error", status: "Its container is #{state}"]

  defp server_status(%{state: {:error, _}}),
    do: [tone: "warning", status: "Docker did not answer"]

  attr :server, :map, required: true

  defp certificate_row(assigns) do
    assigns =
      assign(assigns, [style: @row_style] ++ certificate_status(assigns.server))

    ~H"""
    <.list_item id="mail-certificate-row" tone={@tone} status={@status} style={@style}>
      <:title>Certificate</:title>
      <:sub>For <span class="hl-mono">{@server.certificate_name}</span> only</:sub>
      <:meta>
        {if @status == "Expired", do: "Expired", else: "Expires"}
        <.local_time
          id="mail-certificate-expires"
          at={@server.certificate_expires_at}
          format="day"
        />
      </:meta>
    </.list_item>
    """
  end

  defp certificate_status(server) do
    cond do
      DateTime.before?(server.certificate_expires_at, DateTime.utc_now()) ->
        [tone: "error", status: "Expired"]

      other_name?(server) ->
        [tone: "error", status: "For another address"]

      server.certificate_error ->
        [tone: "warning", status: "Not renewed"]

      true ->
        [tone: "success", status: "Valid"]
    end
  end

  # Its app has another address now, and no release has given it the certificate for that yet.
  defp other_name?(%{certificate_name: name, deployment: %{domain: host}}), do: name != host

  attr :checked, :map, default: nil
  attr :provider, :string, required: true
  attr :now, DateTime, required: true
  attr :publishing?, :boolean, required: true

  defp records_row(assigns) do
    assigns =
      assign(assigns, [style: @row_style] ++ records_status(assigns.checked, assigns.provider))

    ~H"""
    <.list_item id="mail-records-row" tone={@tone} status={@status} style={@style}>
      <:title>DNS records</:title>
      <:sub>{@sub}</:sub>
      <:meta>{checked_at(@checked, @now)}</:meta>
      <:actions>
        <button
          id="mail-publish"
          type="button"
          class="hl-btn hl-btn-sm hl-btn-secondary"
          phx-click="publish_mail_records"
          disabled={@publishing?}
        >
          {if @publishing?, do: "Publishing…", else: "Publish again"}
        </button>
      </:actions>
    </.list_item>
    """
  end

  defp records_status(nil, provider),
    do: [tone: "faint", status: "Checking", sub: "In #{provider}"]

  defp records_status(%{records: {:error, _}}, provider),
    do: [tone: "error", status: "Unknown", sub: "#{provider} did not say which are there"]

  defp records_status(%{records: {:ok, records}}, provider) do
    missing = for {%{name: name}, false} <- records, do: @uses[name]
    count = "#{length(records) - length(missing)} of #{length(records)} in #{provider}."

    case missing do
      [] ->
        [tone: "success", status: "Published", sub: count]

      [one] ->
        [tone: "warning", status: "One missing", sub: "#{count} The one for #{one} is missing."]

      all when length(all) == length(records) ->
        [tone: "warning", status: "All missing", sub: count]

      many ->
        [
          tone: "warning",
          status: "#{length(many)} missing",
          sub: "#{count} The ones for #{listed(many)} are missing."
        ]
    end
  end

  defp listed(words) do
    {others, [last]} = Enum.split(words, -1)
    "#{Enum.join(others, ", ")} and #{last}"
  end

  attr :state, :map, required: true

  defp backup_row(assigns) do
    assigns = assign(assigns, [style: @row_style] ++ backup_status(assigns.state))

    ~H"""
    <.list_item id="mail-backup-row" tone={@tone} status={@status} style={@style}>
      <:title>Backup</:title>
      <:sub>
        <%= if @state.schedule && @state.schedule.enabled do %>
          Every day at
          <.local_time id="mail-backup-daily" at={@state.schedule.next_run_at} format="time" />
        <% else %>
          The daily backup is off
        <% end %>
      </:sub>
      <:meta>
        <%= case @state.backup do %>
          <% nil -> %>
            None yet
          <% %{status: :failed} = job -> %>
            Failed <.local_time id="mail-backup-last" at={job.started_at} format="short" />
          <% job -> %>
            Last <.local_time id="mail-backup-last" at={job.completed_at} format="short" />
        <% end %>
      </:meta>
      <:actions>
        <.link
          id="mail-backups"
          navigate={~p"/deployments/#{@state.server.deployment_id}?tab=backups"}
          class="hl-btn hl-btn-sm hl-btn-secondary"
        >
          Open backups
        </.link>
      </:actions>
    </.list_item>
    """
  end

  defp backup_status(%{backup: %{status: :failed}}), do: [tone: "error", status: "Failed"]

  defp backup_status(%{schedule: %{enabled: true}, backup: nil}),
    do: [tone: "faint", status: "None yet"]

  defp backup_status(%{schedule: %{enabled: true}}), do: [tone: "success", status: "Backed up"]
  defp backup_status(_), do: [tone: "warning", status: "Off"]

  # -- connect an app --

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :help, :string, required: true
  attr :copy, :string, required: true
  attr :value, :string, required: true

  defp address_row(assigns) do
    ~H"""
    <.setting_row id={@id} label={@label} help={@help}>
      <div class="hl-row flex-nowrap justify-end gap-1">
        <span class="hl-mono select-all">{@value}</span>
        <.copy_button label={@copy} value={@value} />
      </div>
    </.setting_row>
    """
  end

  # -- accounts --

  attr :accounts, :any, default: nil
  attr :catch_all, :string, default: nil
  attr :server, :map, required: true

  defp catch_all_row(assigns) do
    ~H"""
    <.form
      for={%{}}
      id="settings-form"
      phx-change="settings_change"
      phx-submit="save_settings"
    >
      <.setting_row
        id="mail-catch-all-row"
        label="Catch-all inbox"
        help="Gets mail to any address that has no account of its own."
      >
        <%= case @accounts do %>
          <% nil -> %>
            <span class="hl-subtle">Asking Stalwart…</span>
          <% {:error, reason} -> %>
            <span id="mail-accounts-error" class="hl-ink-error">Stalwart did not say</span>
            <span class="hl-setting-note">{accounts_error(reason)}</span>
          <% {:ok, accounts} -> %>
            <select
              id="mail-catch-all"
              name="mail[catch_all]"
              class="hl-input hl-mono"
              aria-label="Catch-all inbox"
            >
              {Phoenix.HTML.Form.options_for_select(choices(accounts, @server), @catch_all)}
            </select>
        <% end %>
      </.setting_row>
    </.form>
    """
  end

  # Without the administrator's own account, unless it is the one that is chosen.
  defp choices(%{addresses: addresses, catch_all: catch_all}, server) do
    others = addresses -- [Server.address(server, Server.admin())]
    Enum.uniq(if catch_all, do: others ++ [catch_all], else: [{"Nobody", ""} | others])
  end

  defp accounts_error({:stalwart_cli_failed, _output}) do
    "It is not running, or it refused the API key HIAB made in it. The key is called HIAB in the " <>
      "web admin."
  end

  defp accounts_error(reason), do: Stalwart.describe(reason)

  attr :server, :map, required: true
  attr :account, :string, required: true
  attr :label, :string, required: true
  attr :help, :string, required: true
  attr :revealed, :any, required: true

  defp password_row(assigns) do
    shown? = assigns.account in assigns.revealed
    assigns = assign(assigns, shown?: shown?, value: shown? && password(assigns))

    ~H"""
    <.setting_row id={"mail-password-#{@account}-row"} label={@label} help={@help}>
      <div class="hl-row">
        <input
          id={"mail-password-#{@account}"}
          type={if @shown?, do: "text", else: "password"}
          value={if @shown?, do: @value, else: "••••••••••••"}
          class={["hl-input", @shown? && "hl-mono"]}
          aria-label={@label}
          readonly
        />
        <button
          id={"mail-password-#{@account}-show"}
          type="button"
          class="hl-btn hl-btn-sm hl-btn-secondary"
          phx-click="toggle_mail_password"
          phx-value-account={@account}
        >
          {if @shown?, do: "Hide", else: "Show"}
        </button>
      </div>
    </.setting_row>
    """
  end

  defp password(%{server: server, account: account}) do
    case Password.fetch(server.deployment_id, account) do
      {:ok, password} -> password
      {:error, reason} -> Stalwart.describe(reason)
    end
  end

  # -- DNS records --

  attr :published?, :any, required: true, doc: "nil while it is not known"

  defp published(assigns) do
    ~H"""
    <.state :if={@published? == true} tone="success">Published</.state>
    <.state :if={@published? == false} tone="warning">Missing</.state>
    <.state :if={@published? == nil} tone="subtle">Unknown</.state>
    """
  end

  defp records(%{records: {:ok, records}}, _host), do: records
  defp records(_unknown, host), do: for(spec <- Records.specs(host), do: {spec, nil})

  defp records_error(%{records: {:error, reason}}), do: Stalwart.describe(reason)
  defp records_error(_checked), do: nil

  defp checked_at(nil, _now), do: "Checking…"

  defp checked_at(%{at: at}, now) do
    case max(DateTime.diff(now, at), 0) do
      s when s < 60 -> "Checked #{s} s ago"
      s -> "Checked #{div(s, 60)} min ago"
    end
  end
end
