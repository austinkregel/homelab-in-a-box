defmodule HomelabWeb.ProviderLive.Install do
  @moduledoc """
  Installing Authentik: what it asks, and how far its release is. Setup and Settings both
  have it.

  A page attaches it in `mount/3`, which adds the assigns

    * `provider_install` - the form while it is open, nil until `open/2`
    * `provider_progress` - the install that runs now, or nil
    * `provider_failure` - why the last one failed, or nil
    * `provider_email` - the administrator's address one was given that failed on this page

  and handles its events and the messages of the release.
  """
  use HomelabWeb, :html

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, start_async: 3]

  alias Homelab.Authentik
  alias Homelab.Authentik.{Install, Roles}
  alias Homelab.Deployments
  alias Homelab.Deployments.{Environment, Releases}
  alias HomelabWeb.ProviderLive.{Certificate, Link}

  @doc """
  Attaches it to a page. `ended` is given the socket when an install has finished or failed,
  and returns it.
  """
  def attach(socket, ended) do
    socket
    |> assign(provider_install: nil, provider_progress: nil, provider_failure: nil)
    |> assign(provider_email: nil)
    |> attach_hook(:provider_install, :handle_event, &event/3)
    |> attach_hook(:provider_install, :handle_async, &async/3)
    |> attach_hook(:provider_install, :handle_info, &info(&1, &2, ended))
    |> follow()
  end

  # Shows the install that runs now, if one does, and hears how it goes on.
  defp follow(socket) do
    case Authentik.installing() do
      nil ->
        assign(socket, provider_progress: nil, provider_failure: Authentik.last_failure())

      release ->
        if connected?(socket),
          do: Phoenix.PubSub.subscribe(Homelab.PubSub, Releases.topic(release.deployment_id))

        assign(socket,
          provider_install: nil,
          provider_progress: progress(release),
          provider_failure: nil
        )
    end
  end

  @doc """
  Shows the form, with `email` as the administrator's, or the one of an install that failed
  on this page.
  """
  def open(socket, email) do
    email = socket.assigns.provider_email || email

    assign(socket, :provider_install, %{
      form: form_of(Install.changeset(Install.new(email), %{}, certificate(socket))),
      busy?: false,
      error: nil
    })
  end

  defp answered(socket, params),
    do: Install.new() |> Install.changeset(params, certificate(socket)) |> form_of()

  defp certificate(socket), do: socket.assigns.provider_certificate

  defp form_of(changeset), do: to_form(changeset, as: :install, action: :validate)

  # -- events --

  defp event("open_provider_install", _params, socket) do
    user = socket.assigns[:current_user]
    {:halt, open(socket, user && user.email)}
  end

  defp event(event, _params, %{assigns: %{provider_install: install}} = socket)
       when event in ~w(close_provider_install change_provider_install install_provider) and
              (is_nil(install) or install.busy?),
       do: {:halt, socket}

  defp event("close_provider_install", _params, socket),
    do: {:halt, assign(socket, :provider_install, nil)}

  defp event("change_provider_install", %{"install" => params}, socket) do
    {:halt, update(socket, :provider_install, &%{&1 | form: answered(socket, params)})}
  end

  # It outlives the page: stopped halfway, it would leave apps nothing deploys.
  defp event("install_provider", %{"install" => params}, socket) do
    browser = socket.assigns[:setup_browser]

    {:halt,
     socket
     |> update(
       :provider_install,
       &%{&1 | form: answered(socket, params), busy?: true, error: nil}
     )
     |> start_async(:provider_install, fn ->
       Homelab.Workers.TaskSupervisor
       |> Task.Supervisor.async_nolink(fn -> Install.run(params, browser) end)
       |> Task.await(:infinity)
     end)}
  end

  defp event(_event, _params, socket), do: {:cont, socket}

  # -- answers --

  defp async(:provider_install, {:ok, {:ok, _installing}}, socket), do: {:halt, follow(socket)}

  # There may be no certificate any more, and then the form has to ask one thing more.
  defp async(:provider_install, {:ok, {:error, %Ecto.Changeset{data: %Install{}} = refused}}, s) do
    {:halt,
     s
     |> update(:provider_install, &%{&1 | busy?: false, form: form_of(refused)})
     |> Certificate.ask()}
  end

  defp async(:provider_install, {:ok, {:error, reason}}, socket),
    do: {:halt, refused(socket, Install.describe(reason))}

  # The reason can have the answers in it, and is in the log.
  defp async(:provider_install, {:exit, _reason}, socket),
    do: {:halt, refused(socket, "It stopped unexpectedly. HIAB's log has the reason.")}

  defp async(_name, _result, socket), do: {:cont, socket}

  defp refused(socket, error),
    do: update(socket, :provider_install, &(&1 && %{&1 | busy?: false, error: error}))

  # -- the release --

  # The page hears of releases too: Settings shows which apps still have to move.
  defp info({:release_updated, id}, %{assigns: %{provider_progress: %{id: id}}} = socket, done) do
    case Authentik.installing() do
      %{deployment_id: ^id} = release ->
        {:cont, update(socket, :provider_progress, &progress(release, &1))}

      _ended ->
        case Releases.get_release(socket.assigns.provider_progress.release) do
          %{status: :running} ->
            {:cont, ended(socket, nil, done)}

          # What is left of it is on the app's Releases tab.
          %{status: :rollback_failed, error_message: reason} ->
            left = "Authentik was not installed, and HIAB could not remove all of it: #{reason}"
            {:cont, ended(socket, left, done)}

          # `:install_undone` follows, with the reason.
          _undone ->
            {:cont, socket}
        end
    end
  end

  defp info({:install_undone, reason}, %{assigns: %{provider_progress: %{}}} = socket, done),
    do: {:halt, ended(socket, reason, done)}

  # It can come again once the install has ended.
  defp info({:install_undone, _reason}, socket, _done), do: {:halt, socket}

  defp info(_message, socket, _done), do: {:cont, socket}

  defp ended(socket, failure, done) do
    email = failure && socket.assigns.provider_progress.email

    socket
    |> assign(provider_progress: nil, provider_failure: failure, provider_email: email)
    |> done.()
  end

  @rows [
    {:space, "Space"},
    {:db, "PostgreSQL"},
    {:apps, "Server and worker"},
    {:address, "Address"},
    {:access, "HIAB's access"},
    {:client, "HIAB sign-in client"},
    {:forward_auth, "Forward auth"},
    {:admin, "Admin account"}
  ]

  # What the page shows of a release: one row per thing that is set up.
  defp progress(release) do
    apps =
      for id <- Releases.deployed_ids(release),
          {:ok, app} <- [Deployments.get_deployment(id)],
          into: %{},
          do: {id, app}

    progress(release, %{
      id: release.deployment_id,
      release: release.id,
      email: Enum.find_value(apps, &admin_email/1),
      roles: Map.new(apps, fn {id, app} -> {id, app.app_template.source_id} end),
      subs: Map.new(@rows, fn {key, _title} -> {key, sub(key, release, apps)} end)
    })
  end

  # The names are those from before: an install that failed deletes its space and its apps
  # while the page shows it.
  defp progress(release, %{roles: roles, subs: subs} = known) do
    ordered = Enum.sort_by(release.steps, & &1.position)
    steps = Enum.group_by(ordered, &row(&1, roles))

    Map.merge(known, %{
      undoing?: release.status == :rolling_back,
      rows:
        for {key, title} <- @rows do
          own = Map.get(steps, key, [])

          %{
            key: key,
            title: title,
            sub: subs[key],
            status: status(own),
            problem: Enum.find_value(own, &(&1.status == :failed && &1.reason_message)),
            seconds: seconds(own, ordered)
          }
        end
    })
  end

  defp row(%{resource_handle: %{"part" => part}}, _roles)
       when part in ~w(access worker first_token),
       do: :access

  defp row(%{resource_handle: %{"part" => "use"}}, _roles), do: :admin
  defp row(%{resource_handle: %{"part" => part}}, _roles), do: String.to_existing_atom(part)
  defp row(%{stage: :setup}, _roles), do: :access
  defp row(%{stage: :verification}, _roles), do: :admin
  defp row(%{stage: stage}, _roles) when stage in [:naming, :reachability], do: :address

  defp row(%{resource_handle: handle}, roles) do
    id = handle["deployment_id"]
    if roles[id && String.to_integer(to_string(id))] == "db", do: :db, else: :apps
  end

  # Nothing is deployed before the space is there.
  defp status([]), do: :done

  defp status(steps) do
    states = Enum.map(steps, & &1.status)

    cond do
      Enum.any?(states, &(&1 in [:failed, :compensation_failed])) -> :failed
      Enum.all?(states, &(&1 in [:completed, :skipped])) -> :done
      Enum.all?(states, &(&1 in [:pending, :compensated])) -> :waiting
      true -> :running
    end
  end

  # A step is written when its status changes, and they run one after the other.
  defp seconds([], _all), do: nil

  defp seconds([first | _] = own, all) do
    before = Enum.filter(all, &(&1.position < first.position))

    if status(own) == :done do
      from = List.last(before) || %{updated_at: first.inserted_at}
      DateTime.diff(as_utc(List.last(own).updated_at), as_utc(from.updated_at))
    end
  end

  defp as_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp as_utc(at), do: at

  # A page opened while a failed install is removed finds some of it gone.
  defp sub(:space, %{deployment: %{tenant: %{name: name}}}, _apps), do: name
  defp sub(:address, %{deployment: %{domain: domain}}, _apps), do: domain
  defp sub(key, _release, _apps) when key in [:space, :address], do: nil
  defp sub(:db, _release, _apps), do: Roles.template(:db).image
  defp sub(:apps, _release, _apps), do: Roles.template(:server).image

  defp sub(:access, _release, _apps),
    do: "API token, sign-in flows, signing key and email mapping"

  defp sub(:client, _release, _apps), do: Homelab.SignInProvider.client_spec(true).slug
  defp sub(:forward_auth, _release, _apps), do: "For the apps set to SSO"

  defp sub(:admin, _release, apps),
    do: Enum.find_value(apps, &admin_email/1) || Roles.first_admin()

  defp admin_email({id, %{app_template: %{source_id: "worker"}}}) do
    {:ok, env} = Environment.values(id)
    env[Roles.first_variables().email]
  end

  defp admin_email(_app), do: nil

  # -- what it asks --

  attr :install, :map, required: true, doc: "the assign `provider_install`"
  attr :certificate, :any, required: true, doc: "the assign `provider_certificate`"

  def install_form(assigns) do
    assigns =
      assign(assigns,
        form: assigns.install.form,
        sso: Homelab.SignInProvider.on_sso("authentik"),
        asks_acme_email?: Install.asks_acme_email?(assigns.certificate)
      )

    ~H"""
    <.form
      for={@form}
      id="install-provider-form"
      phx-change="change_provider_install"
      phx-submit="install_provider"
      class="flex flex-col gap-4"
      autocomplete="off"
    >
      <.notice
        :if={@install.error}
        id="install-provider-error"
        tone="error"
        title="Authentik was not installed"
      >
        {@install.error}
      </.notice>
      <div class="hl-field">
        Provider
        <.item_list>
          <.list_item id="install-provider-authentik">
            <:title>Authentik</:title>
            <:sub>OIDC and forward auth · PostgreSQL, server and worker</:sub>
          </.list_item>
        </.item_list>
        <span class="hl-help">HIAB doesn't install aut.hair. It can link one you run.</span>
      </div>
      <.input
        field={@form[:domain]}
        id="install-provider-domain"
        type="text"
        label="Address"
        class="hl-input hl-mono"
        phx-debounce="300"
      />
      <.input
        field={@form[:space]}
        id="install-provider-space"
        type="select"
        label="Space"
        options={Install.space_options()}
      />
      <.input
        field={@form[:email]}
        id="install-provider-email"
        type="email"
        label="Admin email"
        phx-debounce="300"
      />
      <div :if={@asks_acme_email?}>
        <.input
          field={@form[:acme_email]}
          id="install-provider-acme-email"
          type="email"
          label="Email for certificates"
          phx-debounce="300"
        />
        <p class="hl-help text-xs">
          Nobody can sign in at Authentik without a certificate. Let's Encrypt registers the
          account with this address.
        </p>
      </div>
      <.kv_card id="install-provider-consequences" title="Set up by HIAB">
        <.kv_row label="HIAB sign-in">
          OIDC client <span class="hl-mono">{Homelab.SignInProvider.client_spec(true).slug}</span>
        </.kv_row>
        <.kv_row label="Forward auth">Authentik's embedded outpost</.kv_row>
        <Link.replaced_address />
        <.kv_row label="Email addresses">HIAB is told they are verified</.kv_row>
        <.kv_row label="Backups">Its volumes, like any app's</.kv_row>
      </.kv_card>
      <.notice
        :if={@sso.apps != []}
        id="install-provider-sso"
        tone="warning"
        title={"#{Link.apps(length(@sso.apps))} on SSO will ask the new Authentik"}
      >
        HIAB restarts them for that as soon as it is installed. Only {Roles.first_admin()} has an
        account there then. Nobody else can open them until you have given people accounts.
      </.notice>
      <Link.outside sso={@sso} name={Roles.name()} />
      <.notice
        id="install-provider-password"
        tone="info"
        title="The admin's first password is shown here when the install finishes"
      >
        HIAB forgets it when you have signed in there.
      </.notice>
    </.form>
    """
  end

  attr :install, :map, required: true
  attr :lifted, :boolean, default: false, doc: "as setup's forward button"

  def install_button(assigns) do
    ~H"""
    <button
      id="install-provider-submit"
      type="submit"
      form="install-provider-form"
      class={["hl-btn hl-btn-primary", @lifted && "hl-btn-lifted"]}
      disabled={@install.busy?}
    >
      {if @install.busy?, do: "Installing…", else: "Install Authentik"}
    </button>
    """
  end

  attr :install, :map, required: true
  attr :certificate, :any, required: true

  def install_dialog(assigns) do
    ~H"""
    <.dialog
      id="install-provider-dialog"
      icon="hero-key"
      title="Install a provider"
      sub="People sign in there to HIAB, and to the apps set to SSO."
      size="xl"
      on_cancel="close_provider_install"
    >
      <.install_form install={@install} certificate={@certificate} />
      <:actions>
        <button
          id="install-provider-cancel"
          type="button"
          class="hl-btn"
          phx-click="close_provider_install"
          disabled={@install.busy?}
        >
          Cancel
        </button>
        <.install_button install={@install} />
      </:actions>
    </.dialog>
    """
  end

  # -- how far it is --

  attr :progress, :map, required: true, doc: "the assign `provider_progress`"

  def progress_list(assigns) do
    ~H"""
    <.item_list id="provider-progress" role="status">
      <.list_item
        :for={row <- @progress.rows}
        id={"provider-progress-#{row.key}"}
        tone={tone(row.status)}
        status={word(row.status)}
        status_icon={glyph(row.status)}
        busy={row.status == :running}
        data-status={row.status}
      >
        <:title>{row.title}</:title>
        <:sub>
          {row.problem || row.sub}{if row.key == :address and row.status == :running,
            do: " · waiting for the certificate"}
        </:sub>
        <:meta :if={row.seconds}>{duration(row.seconds)}</:meta>
      </.list_item>
    </.item_list>
    <.notice
      :if={@progress.undoing?}
      id="provider-progress-undoing"
      tone="warning"
      title="The install failed"
    >
      HIAB is removing what it made.
    </.notice>
    """
  end

  defp tone(:done), do: "success"
  defp tone(:running), do: "info"
  defp tone(:failed), do: "error"
  defp tone(:waiting), do: "subtle"

  defp word(:done), do: "Done"
  defp word(:running), do: "In progress"
  defp word(:failed), do: "Failed"
  defp word(:waiting), do: "Waiting"

  defp glyph(:done), do: "hero-check-circle-mini"
  defp glyph(:running), do: "hero-arrow-path"
  defp glyph(:failed), do: "hero-x-circle-mini"
  defp glyph(:waiting), do: "hero-clock"

  defp duration(seconds) when seconds < 60, do: "#{seconds} s"

  defp duration(seconds) do
    rest = seconds |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{div(seconds, 60)} min #{rest} s"
  end

  attr :reason, :string, required: true

  @doc "Why the last install failed."
  def failure(assigns) do
    ~H"""
    <.notice id="provider-failure" tone="error" title="The last install failed">{@reason}</.notice>
    """
  end
end
