defmodule HomelabWeb.SetupLive do
  @moduledoc """
  Multi-step first-run setup wizard for Homelab.
  """
  use HomelabWeb, :live_view

  alias Homelab.Settings
  alias Homelab.Auth.{KnownIssuer, OidcDiscovery}
  alias Homelab.Docker.Client, as: DockerClient
  alias Homelab.Networking.Hostname
  alias Homelab.SignInProvider
  alias Homelab.Tenants
  alias Homelab.Tenants.Tenant
  alias HomelabWeb.ProviderLive.{Certificate, Confirm, Install, Link, Unlink}

  @authentication 3

  @impl true
  def mount(params, _session, socket) do
    if connected?(socket) do
      Settings.subscribe()
    end

    step = parse_step(params)

    socket =
      socket
      |> Certificate.attach(&(&1.assigns.step == @authentication))
      |> Install.attach(&load_provider/1)
      |> Link.attach(fn socket, said -> socket |> put_flash(:info, said) |> load_provider() end)
      |> Unlink.attach(fn socket, said -> socket |> put_flash(:info, said) |> load_provider() end)
      |> assign(:provider, SignInProvider.current())
      |> assign(:way, nil)
      |> assign(:step, step)
      |> assign(:page_title, "Setup")
      |> assign(:instance_name, Settings.get("instance_name", ""))
      |> assign(:base_domain, Settings.get("base_domain", ""))
      |> assign(:step1_form, step1_form(step1_params()))
      |> assign(:oidc_form, oidc_form(oidc_params()))
      |> assign(:oidc_discovery, nil)
      |> assign(:oidc_test_result, nil)
      |> assign(:docker_info, nil)
      |> assign(:selected_orchestrator, nil)
      |> assign(:orchestrator_unknown, nil)
      |> assign(:selected_gateway, Settings.get("gateway"))
      |> assign(:swarm_available?, false)
      |> assign(:space_form, to_form(Tenants.change_tenant(%Tenant{})))
      |> maybe_check_docker()
      |> assign(:created_space, nil)
      |> assign(:setup_refusal, nil)

    {:ok, socket}
  end

  @impl true
  def handle_info({:setting_changed, _key}, socket) do
    {:noreply, socket}
  end

  def handle_info(:check_docker, socket) do
    {:noreply, maybe_check_docker(socket)}
  end

  # `ProviderLive.Install` has shown how the install goes on.
  def handle_info({:release_updated, _deployment_id}, socket), do: {:noreply, socket}

  defp step1_params do
    %{
      "instance_name" => Settings.get("instance_name", ""),
      "base_domain" => Settings.get("base_domain", "")
    }
  end

  defp oidc_params do
    %{
      "oidc_issuer" => Settings.get("oidc_issuer", ""),
      "oidc_client_id" => Settings.get("oidc_client_id", ""),
      "oidc_client_secret" => ""
    }
  end

  defp step1_form(params), do: to_form(params, as: :step1)
  defp oidc_form(params), do: to_form(params, as: :oidc)

  defp maybe_check_docker(socket) do
    if socket.assigns.step == 2 and connected?(socket) do
      case DockerClient.get("/info") do
        {:ok, info} ->
          swarm_active? = get_in(info, ["Swarm", "LocalNodeState"]) == "active"

          socket
          |> assign(:docker_info, {:ok, info})
          |> assign(:swarm_available?, swarm_active?)

        {:error, reason} ->
          assign(socket, :docker_info, {:error, reason})
      end
    else
      socket
    end
  end

  # Starts the step on the orchestrator in effect: the recorded one, or, with none
  # recorded, the one the daemon runs. When the daemon cannot be asked nothing is
  # selected, and the step says why.
  defp preselect_orchestrator(socket) do
    if connected?(socket) do
      case Homelab.Config.fetch_orchestrator() do
        {:ok, module} ->
          socket
          |> assign(:selected_orchestrator, module.driver_id())
          |> assign(:orchestrator_unknown, nil)

        {:error, reason} ->
          socket
          |> assign(:selected_orchestrator, nil)
          |> assign(:orchestrator_unknown, reason)
      end
    else
      socket
    end
  end

  @impl true
  def handle_params(params, uri, socket) do
    step = parse_step(params)
    socket = assign(socket, step: step, own_address?: Confirm.own_address?(uri))

    socket =
      cond do
        step == 2 ->
          socket
          |> maybe_check_docker()
          |> preselect_orchestrator()

        step == @authentication ->
          socket |> Certificate.ask() |> choose_way(params["way"])

        step == 5 ->
          mark_setup_completed(socket)

        true ->
          socket
      end

    {:noreply, socket}
  end

  # How HIAB gets somewhere to sign people in: it installs a provider, links one, or is given
  # the client of any other. Without an answer, the one that is in use already.
  defp choose_way(socket, way) do
    way =
      cond do
        way in ~w(install link oidc) -> way
        oidc_configured?() -> "oidc"
        true -> "install"
      end

    socket = assign(socket, :way, way)

    case way do
      "install" when is_nil(socket.assigns.provider_install) -> Install.open(socket, nil)
      "link" when is_nil(socket.assigns.provider_link) -> Link.open(socket)
      _ -> socket
    end
  end

  defp load_provider(socket) do
    provider = SignInProvider.current()
    socket = assign(socket, :provider, provider)
    if provider, do: socket, else: choose_way(socket, socket.assigns.way)
  end

  defp parse_step(params) do
    case params["step"] do
      nil ->
        1

      s when is_binary(s) ->
        case Integer.parse(s) do
          {n, _} when n in 1..5 -> n
          _ -> 1
        end
    end
  end

  # Mirrors the guard in `Homelab.Bootstrap.maybe_seed_from_env/0`: only mark setup
  # complete if OIDC actually got configured.
  #
  # `step` comes straight off the query string, so `GET /setup?step=5` used to write
  # `setup_completed` on an instance with no issuer, no client id and no space. That is
  # not a cosmetic skip: `RequireAuth` deliberately lets every request through while
  # setup is incomplete, so writing the key flips authentication ON against a provider
  # that does not exist -- `/auth/oidc` cannot complete, and the only way back in is a
  # pre-placed break-glass token. Refuse, and put the operator on the step that is
  # actually missing rather than on a page that claims success.
  defp mark_setup_completed(socket) do
    if oidc_configured?() do
      case Settings.mark_setup_completed() do
        {:ok, _setting} ->
          assign(socket, :setup_refusal, nil)

        {:error, changeset} ->
          assign(socket, :setup_refusal, Settings.describe_refusal(changeset))
      end
    else
      socket
      |> put_flash(
        :error,
        if(SignInProvider.pending(),
          do:
            "Setup can't be finished yet: sign in at #{SignInProvider.name(socket.assigns.provider)} once. Until that works, finishing setup would lock everyone out.",
          else:
            "Setup can't be finished yet: HIAB has nowhere to sign people in. Finishing it now would lock everyone out."
        )
      )
      |> push_patch(to: ~p"/setup?step=#{@authentication}")
    end
  end

  defp oidc_configured? do
    present? = fn key -> Settings.get(key) not in [nil, ""] end
    present?.("oidc_issuer") and present?.("oidc_client_id")
  end

  @impl true
  # Step 1: Welcome
  # The base domain is stored the way `Hostname` normalizes it, and a value that is not a
  # hostname keeps the wizard on this step with an error on the field.
  def handle_event(
        "save_step_1",
        %{"step1" => %{"instance_name" => name, "base_domain" => domain} = params},
        socket
      ) do
    if Hostname.valid?(domain) do
      domain = Hostname.normalize(domain)

      case Settings.put_all([{"instance_name", name}, {"base_domain", domain}]) do
        :ok ->
          {:noreply,
           socket
           |> assign(:instance_name, name)
           |> assign(:base_domain, domain)
           |> push_patch(to: ~p"/setup?step=2")}

        {:error, changeset} ->
          {:noreply, put_refusal(socket, changeset)}
      end
    else
      # String-keyed, as the template reads the field: `@step1_form["base_domain"]`.
      errors = [
        {"base_domain",
         {"Enter a hostname with at least two labels, such as lab.example.com.", []}}
      ]

      {:noreply, assign(socket, :step1_form, to_form(params, as: :step1, errors: errors))}
    end
  end

  def handle_event("validate_step_1", %{"step1" => params}, socket) do
    form = step1_form(params)
    {:noreply, assign(socket, :step1_form, form)}
  end

  # Step 3: Authentication, with the client of any OIDC provider
  def handle_event("discover_oidc", _params, socket) do
    url = get_oidc_issuer_from_form(socket)

    # A document that answers is not enough: sign-in is the authorization code flow, so
    # an issuer whose document rules that out has failed discovery as far as HIAB goes.
    result =
      if url != "" do
        with {:ok, discovery} <- OidcDiscovery.discover(url),
             :ok <- OidcDiscovery.check_code_flow(discovery) do
          {:ok, discovery}
        else
          {:error, problem} -> {:error, OidcDiscovery.describe(problem, url)}
        end
      else
        nil
      end

    {:noreply,
     socket
     |> assign(:oidc_discovery, result)
     |> assign(:oidc_test_result, nil)}
  end

  def handle_event("test_oidc", _params, socket) do
    url = get_oidc_issuer_from_form(socket)

    result =
      if url != "" do
        # Sent on to a page of its own, a provider answers, and HIAB does not go there.
        case Req.get(String.trim_trailing(url, "/"),
               retry: false,
               redirect: false,
               receive_timeout: 5_000
             ) do
          {:ok, %Req.Response{status: status}} when status in 200..399 ->
            {:ok, "Connection successful"}

          {:ok, %Req.Response{status: status}} ->
            {:error, "HTTP #{status}"}

          {:error, reason} ->
            {:error, inspect(reason)}
        end
      else
        {:error, "Enter an OIDC Issuer URL first"}
      end

    {:noreply, assign(socket, :oidc_test_result, result)}
  end

  def handle_event("validate_oidc", %{"oidc" => params}, socket) do
    form = oidc_form(params)
    {:noreply, assign(socket, :oidc_form, form)}
  end

  def handle_event("save_oidc", %{"oidc" => oidc_params}, socket) do
    issuer = oidc_params["oidc_issuer"] || ""
    client_id = oidc_params["oidc_client_id"] || ""
    secret = oidc_params["oidc_client_secret"] || ""

    # Completing setup turns sign-in on against this issuer, so one that can't do the
    # authorization code flow (or can't be reached) is refused, as Settings refuses it,
    # rather than saved to lock everyone out.
    if issuer == "" or client_id == "" do
      {:noreply, put_flash(socket, :error, "Issuer URL and Client ID are required.")}
    else
      with {:ok, named} <- OidcDiscovery.verify_code_flow(issuer),
           :ok <- store_oidc(issuer, named, client_id, secret) do
        {:noreply, push_patch(socket, to: ~p"/setup?step=4")}
      else
        {:error, %Ecto.Changeset{} = changeset} ->
          {:noreply, put_refusal(socket, changeset)}

        {:error, message} ->
          # String-keyed, as the template reads the field: `@oidc_form["oidc_issuer"]`.
          # The secret is not rendered back into the page, as on mount.
          errors = [{"oidc_issuer", {message, []}}]
          params = Map.put(oidc_params, "oidc_client_secret", "")
          {:noreply, assign(socket, :oidc_form, to_form(params, as: :oidc, errors: errors))}
      end
    end
  end

  def handle_event("validate_space", %{"tenant" => params}, socket) do
    params = maybe_auto_generate_slug(params)
    form = to_form(Tenants.change_tenant(%Tenant{}, params), as: :tenant)
    {:noreply, assign(socket, :space_form, form)}
  end

  def handle_event("generate_slug", _params, socket) do
    params = socket.assigns.space_form.params || %{}
    name = params["name"] || ""
    slug = params["slug"] || ""

    new_slug =
      if name != "" and slug == "" do
        slugify(name)
      else
        slug
      end

    params = Map.put(params, "slug", new_slug)
    form = to_form(Tenants.change_tenant(%Tenant{}, params), as: :tenant)
    {:noreply, assign(socket, :space_form, form)}
  end

  def handle_event("create_space", %{"tenant" => params}, socket) do
    params = maybe_auto_generate_slug(params)

    case Tenants.create_tenant(params) do
      {:ok, tenant} ->
        {:noreply,
         socket
         |> assign(:created_space, tenant)
         |> assign(:space_form, to_form(Tenants.change_tenant(%Tenant{})))
         |> push_patch(to: ~p"/setup?step=5")}

      {:error, changeset} ->
        {:noreply, assign(socket, :space_form, to_form(changeset))}
    end
  end

  def handle_event("select_orchestrator", %{"driver" => driver_id}, socket) do
    {:noreply, assign(socket, :selected_orchestrator, driver_id)}
  end

  def handle_event("select_gateway", %{"driver" => driver_id}, socket) do
    {:noreply, assign(socket, :selected_gateway, driver_id)}
  end

  # Nothing-selected arrives as nil or as "", and neither may be recorded. nil is what the
  # step starts on when the daemon cannot say which orchestrator the host runs. "" is the
  # one a truthiness check does not cover. `select_orchestrator` assigns whatever `driver`
  # the client sends, so a non-blank id is recorded only when it names a driver.
  def handle_event("save_infrastructure", _params, socket) do
    driver_id = socket.assigns.selected_orchestrator

    if blank?(driver_id) do
      {:noreply, put_flash(socket, :error, "Please select an orchestrator.")}
    else
      with {:ok, _module} <- Homelab.Config.put_orchestrator(driver_id),
           :ok <- save_gateway(socket.assigns.selected_gateway) do
        step = min(socket.assigns.step + 1, 5)
        {:noreply, push_patch(socket, to: ~p"/setup?step=#{step}")}
      else
        # The orchestrator is recorded by then; only the gateway is not.
        {:error, {:gateway, changeset}} ->
          {:noreply, put_flash(socket, :error, Settings.describe_refusal(changeset))}

        {:error, reason} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "Orchestrator not saved: " <> Homelab.Config.describe_orchestrator_error(reason)
           )}
      end
    end
  end

  def handle_event("next", _params, socket) do
    step = min(socket.assigns.step + 1, 5)
    {:noreply, push_patch(socket, to: ~p"/setup?step=#{step}")}
  end

  def handle_event("back", _params, socket) do
    step = max(socket.assigns.step - 1, 1)
    {:noreply, push_patch(socket, to: ~p"/setup?step=#{step}")}
  end

  defp blank?(value), do: value in [nil, ""]

  defp save_gateway(gateway) do
    if blank?(gateway) do
      :ok
    else
      case Settings.set("gateway", gateway) do
        {:ok, _setting} -> :ok
        {:error, changeset} -> {:error, {:gateway, changeset}}
      end
    end
  end

  # A blank secret is not written: the field is never rendered back, so blank means the
  # stored one stays.
  defp store_oidc(issuer, named, client_id, secret) do
    secret = if secret == "", do: [], else: [{"oidc_client_secret", secret, encrypt: true}]

    Settings.put_all([
      {"oidc_issuer", issuer},
      KnownIssuer.change(issuer, named),
      {"oidc_client_id", client_id} | secret
    ])
  end

  defp put_refusal(socket, changeset),
    do: put_flash(socket, :error, "Nothing was saved. " <> Settings.describe_refusal(changeset))

  defp get_oidc_issuer_from_form(socket) do
    form = socket.assigns.oidc_form
    form.params["oidc_issuer"] || ""
  end

  defp maybe_auto_generate_slug(params) do
    name = params["name"] || ""
    slug = params["slug"] || ""

    new_slug =
      if name != "" and slug == "" do
        slugify(name)
      else
        slug
      end

    Map.put(params, "slug", new_slug)
  end

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9\s-]/, "")
    |> String.replace(~r/[\s]+/, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
  end

  # Authentication comes after Infrastructure, for installing a provider deploys apps.
  @steps ["Instance", "Infrastructure", "Authentication", "First space", "Done"]

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :steps, @steps)

    ~H"""
    <Layouts.setup flash={@flash} page_title={@page_title} steps={@steps} current={@step}>
      <:title>{step_title(@step, assigns)}</:title>
      {step_content(assigns)}
      <:actions>{step_actions(assigns)}</:actions>
    </Layouts.setup>
    """
  end

  defp step_title(1, _assigns), do: "Configure your Homelab instance"
  defp step_title(2, _assigns), do: "Verify infrastructure connectivity"
  defp step_title(3, %{provider_progress: %{}}), do: "Installing Authentik"
  defp step_title(3, _assigns), do: "Sign-in provider"
  defp step_title(4, _assigns), do: "Create your first space"

  defp step_title(5, %{setup_refusal: refusal}) when is_binary(refusal),
    do: "Setup is not finished"

  defp step_title(5, _assigns), do: "You’re all set"

  defp step_content(assigns) do
    case assigns.step do
      1 -> render_step1(assigns)
      2 -> render_infrastructure(assigns)
      3 -> render_authentication(assigns)
      4 -> render_step4(assigns)
      5 -> render_step5(assigns)
    end
  end

  # Each step's forward button sits under its cards, outside the step's form, so a submit
  # button names its form with the `form` attribute.
  defp step_actions(%{step: 1} = assigns) do
    ~H"""
    <button
      id="setup-next"
      type="submit"
      form="step1-form"
      class="hl-btn hl-btn-primary hl-btn-lifted"
    >
      Next
    </button>
    """
  end

  defp step_actions(%{step: 2} = assigns) do
    ~H"""
    <.back_button />
    <button
      id="setup-next"
      type="button"
      phx-click="save_infrastructure"
      class="hl-btn hl-btn-primary hl-btn-lifted"
    >
      Next
    </button>
    """
  end

  defp step_actions(%{step: 3, provider: %{"sign_in" => "pending"}} = assigns) do
    ~H"""
    <.back_button />
    <div class="hl-row">
      <button
        id="setup-unlink-provider"
        type="button"
        phx-click="open_provider_unlink"
        class="hl-btn hl-btn-secondary"
      >
        Use another provider
      </button>
      <Confirm.confirm_button
        provider={@provider}
        own_address?={@own_address?}
        page={~p"/setup?step=3"}
        class="hl-btn hl-btn-primary hl-btn-lifted"
      />
    </div>
    """
  end

  defp step_actions(%{step: 3, provider: %{}} = assigns) do
    ~H"""
    <.back_button />
    <button
      id="setup-next"
      type="button"
      phx-click="next"
      class="hl-btn hl-btn-primary hl-btn-lifted"
    >
      Next
    </button>
    """
  end

  defp step_actions(%{step: 3, provider_progress: %{}} = assigns) do
    ~H"""
    <.back_button disabled />
    <button id="setup-next" type="button" disabled class="hl-btn hl-btn-primary hl-btn-lifted">
      Next
    </button>
    """
  end

  defp step_actions(%{step: 3, way: "install"} = assigns) do
    ~H"""
    <.back_button />
    <Install.install_button install={@provider_install} lifted />
    """
  end

  defp step_actions(%{step: 3, way: "link"} = assigns) do
    ~H"""
    <.back_button />
    <div class="hl-row"><Link.link_buttons link={@provider_link} /></div>
    """
  end

  defp step_actions(%{step: 3} = assigns) do
    ~H"""
    <.back_button />
    <div class="hl-row">
      <button id="setup-test-oidc" type="button" phx-click="test_oidc" class="hl-btn hl-btn-secondary">
        Test connection
      </button>
      <button
        id="setup-next"
        type="submit"
        form="oidc-form"
        class="hl-btn hl-btn-primary hl-btn-lifted"
      >
        Next
      </button>
    </div>
    """
  end

  defp step_actions(%{step: 4} = assigns) do
    ~H"""
    <.back_button />
    <.button
      id="setup-create-space"
      type="submit"
      form="step4-form"
      label="Create space"
      class="hl-btn hl-btn-primary hl-btn-lifted"
    />
    """
  end

  defp step_actions(%{step: 5, setup_refusal: refusal} = assigns) when is_binary(refusal) do
    ~H"""
    <.link id="setup-retry-complete" patch={~p"/setup?step=5"} class="hl-btn hl-btn-primary">
      Try again
    </.link>
    """
  end

  defp step_actions(%{step: 5} = assigns) do
    ~H"""
    <.link id="setup-go-to-dashboard" navigate={~p"/"} class="hl-btn hl-btn-primary hl-btn-lifted">
      Go to dashboard <.icon name="hero-arrow-right" class="hl-icon size-4" />
    </.link>
    """
  end

  attr :disabled, :boolean, default: false

  defp back_button(assigns) do
    ~H"""
    <button id="setup-back" type="button" phx-click="back" disabled={@disabled} class="hl-btn">
      Back
    </button>
    """
  end

  defp render_step1(assigns) do
    assigns =
      assign(
        assigns,
        :domain_warning,
        SignInProvider.base_domain_warning(assigns.step1_form["base_domain"].value)
      )

    ~H"""
    <section class="hl-card">
      <.form
        for={@step1_form}
        id="step1-form"
        phx-change="validate_step_1"
        phx-submit="save_step_1"
        class="hl-auth-body"
      >
        <.input
          field={@step1_form["instance_name"]}
          type="text"
          label="Instance name"
          placeholder="My Homelab"
        />
        <.input
          field={@step1_form["base_domain"]}
          type="text"
          label="Base domain"
          placeholder="lab.example.com"
          class="hl-input hl-mono"
        />
        <.notice
          :if={@domain_warning}
          id="setup-domain-warning"
          tone="warning"
          title="The sign-in provider depends on the base domain"
        >
          {@domain_warning}
        </.notice>
      </.form>
    </section>
    """
  end

  @ways [
    {"install", "Install one"},
    {"link", "Use one you run"},
    {"oidc", "Another OIDC provider"}
  ]

  defp render_authentication(%{provider: %{"sign_in" => "pending"}} = assigns) do
    ~H"""
    <Confirm.confirm_card
      provider={@provider}
      user={@current_user}
      browser={@setup_browser}
      certificate={@provider_certificate}
      own_address?={@own_address?}
    />
    <Unlink.unlink_dialog :if={@provider_unlink} unlink={@provider_unlink} />
    """
  end

  defp render_authentication(%{provider: %{}} = assigns) do
    ~H"""
    <.kv_card
      id="setup-provider"
      title={"HIAB signs people in at #{SignInProvider.name(@provider)}"}
      icon="hero-check"
    >
      <.kv_row label="Address">
        <span class="hl-mono">{@provider["access"]["address"]}</span>
      </.kv_row>
    </.kv_card>
    """
  end

  defp render_authentication(%{provider_progress: %{}} = assigns) do
    ~H"""
    <Install.progress_list progress={@provider_progress} />
    """
  end

  defp render_authentication(assigns) do
    assigns = assign(assigns, :ways, @ways)

    ~H"""
    <Install.failure :if={@provider_failure} reason={@provider_failure} />

    <div id="setup-ways" class="hl-row" role="group" aria-label="Sign-in provider">
      <.link
        :for={{way, label} <- @ways}
        id={"setup-way-#{way}"}
        patch={~p"/setup?step=3&way=#{way}"}
        aria-current={@way == way && "true"}
        class={["hl-btn hl-btn-sm hl-btn-secondary", @way == way && "hl-primary"]}
      >
        {label}
      </.link>
    </div>

    <section :if={@way == "install"} class="hl-card">
      <div class="hl-auth-body">
        <Install.install_form install={@provider_install} certificate={@provider_certificate} />
      </div>
    </section>
    <section :if={@way == "link"} class="hl-card">
      <div class="hl-auth-body">
        <Link.link_form link={@provider_link} certificate={@provider_certificate} />
      </div>
    </section>
    <%= if @way == "oidc" do %>
      {render_oidc(assigns)}
    <% end %>
    """
  end

  defp render_oidc(assigns) do
    callback_url = build_callback_url(assigns.base_domain)

    assigns = assign(assigns, :callback_url, callback_url)

    ~H"""
    <.kv_card
      id="setup-provider-values"
      title="Provider values"
      aside="Enter these when you create the client"
    >
      <.copy_row
        label="Redirect / callback URL"
        copy_label="Copy redirect URL"
        value={@callback_url}
      />
      <.copy_row
        label="Sign-out / post-logout URL"
        copy_label="Copy sign-out URL"
        value={build_logout_url(@base_domain)}
      />
      <.kv_row label="Required scopes">
        <span class="inline-flex gap-1">
          <span class="hl-tag">openid</span>
          <span class="hl-tag">email</span>
          <span class="hl-tag">profile</span>
        </span>
      </.kv_row>
      <.kv_row label="Grant type">Authorization code</.kv_row>
      <.kv_row label="Client type">Confidential, with a client secret</.kv_row>
    </.kv_card>

    <section class="hl-card">
      <.form
        for={@oidc_form}
        id="oidc-form"
        phx-change="validate_oidc"
        phx-submit="save_oidc"
        class="hl-auth-body"
      >
        <.input
          field={@oidc_form["oidc_issuer"]}
          type="url"
          label="OIDC issuer URL"
          placeholder="https://accounts.google.com"
          phx-blur="discover_oidc"
          class="hl-input hl-mono"
        />

        <div :if={@oidc_discovery != nil} id="setup-oidc-discovery" class="contents">
          <%= case @oidc_discovery do %>
            <% {:ok, discovery} -> %>
              <.notice
                id="setup-oidc-discovered"
                tone="success"
                icon="hero-check-circle"
                title="OIDC discovery successful"
              >
                {capability_summary(discovery)}
              </.notice>
              <.input
                field={@oidc_form["oidc_client_id"]}
                type="text"
                label="Client ID"
                class="hl-input hl-mono"
              />
              <.input
                field={@oidc_form["oidc_client_secret"]}
                type="password"
                label="Client secret"
              />
            <% {:error, reason} -> %>
              <.notice
                id="setup-oidc-discovery-failed"
                tone="error"
                title="Failed to discover OIDC configuration"
              >
                {reason}
              </.notice>
            <% nil -> %>
              <p class="hl-help">
                Enter an OIDC Issuer URL and blur the field to discover capabilities.
              </p>
          <% end %>
        </div>

        <p :if={@oidc_discovery == nil} id="setup-oidc-discovery-hint" class="hl-help">
          Enter your OIDC provider URL (e.g. Keycloak, Authentik, Google) and tab out to discover.
        </p>

        <%= case @oidc_test_result do %>
          <% {:ok, msg} -> %>
            <.result_notice id="setup-oidc-test-result" tone="success" title={msg} />
          <% {:error, msg} -> %>
            <.result_notice id="setup-oidc-test-result" tone="error" title={msg} />
          <% nil -> %>
        <% end %>
      </.form>
    </section>
    """
  end

  # Names the capabilities discovery found, and the ones it did not, as one or two sentences:
  # "Authorization code, device code and refresh token are supported."
  defp capability_summary(discovery) do
    {supported, missing} =
      Enum.split_with(
        [
          {"authorization code", OidcDiscovery.supports_authorization_code?(discovery)},
          {"device code", OidcDiscovery.supports_device_flow?(discovery)},
          {"refresh token", OidcDiscovery.supports_refresh?(discovery)}
        ],
        fn {_name, supported?} -> supported? end
      )

    [capability_sentence(supported, "supported"), capability_sentence(missing, "not supported")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp capability_sentence([], _state), do: nil

  defp capability_sentence(capabilities, state) do
    names = Enum.map(capabilities, fn {name, _supported?} -> name end)
    verb = if length(names) == 1, do: "is", else: "are"
    String.capitalize(join_names(names)) <> " #{verb} #{state}."
  end

  defp join_names([name]), do: name

  defp join_names(names) do
    {init, [last]} = Enum.split(names, -1)
    Enum.join(init, ", ") <> " and " <> last
  end

  attr :id, :string, required: true
  attr :tone, :string, required: true, values: ~w(success error)
  attr :title, :string, required: true

  # A notice that is only its title: what the connection test found.
  defp result_notice(assigns) do
    ~H"""
    <div
      id={@id}
      class={["hl-notice", "hl-#{@tone}"]}
      role={if @tone == "error", do: "alert", else: "status"}
    >
      <.icon
        name={if @tone == "error", do: "hero-exclamation-triangle", else: "hero-check-circle"}
        class="hl-icon size-4"
      />
      <div><strong>{@title}</strong></div>
    </div>
    """
  end

  defp render_infrastructure(assigns) do
    orchestrators = Homelab.Config.orchestrators()
    gateways = Homelab.Config.gateways()

    assigns =
      assigns
      |> assign(:orchestrators, orchestrators)
      |> assign(:gateways, gateways)

    ~H"""
    <%= case @docker_info do %>
      <% {:ok, info} -> %>
        <div id="setup-docker" class="hl-kv">
          <div class="hl-kv-head">
            Docker<span class="hl-kv-aside"><.state tone="success">Connected</.state></span>
          </div>
          <.kv_row label="Version">
            <span class="hl-mono">{info["ServerVersion"] || "—"}</span>
          </.kv_row>
          <.kv_row label="Containers">{info["Containers"] || 0}</.kv_row>
          <.kv_row label="Images">{info["Images"] || 0}</.kv_row>
          <.kv_row id="setup-docker-swarm" label="Swarm">
            <%= if @swarm_available? do %>
              <.state tone="success">Active</.state>
            <% else %>
              Inactive
            <% end %>
          </.kv_row>
        </div>
      <% {:error, reason} -> %>
        <.notice id="setup-docker-error" tone="error" title="Docker not connected">
          {format_docker_error(reason)}
        </.notice>
      <% nil -> %>
        <p id="setup-docker-checking" class="hl-row hl-subtle">
          <.icon name="hero-arrow-path" class="hl-icon size-4 motion-safe:animate-spin" />
          Checking Docker connection...
        </p>
    <% end %>

    <section id="setup-orchestrators">
      <.section_heading title="Container orchestrator" />
      <.notice
        :if={@orchestrator_unknown}
        id="setup-orchestrator-unknown"
        tone="error"
        title="Could not tell which orchestrator this host runs"
      >
        {orchestrator_unknown_text(@orchestrator_unknown)}
        <:details>{orchestrator_unknown_detail(@orchestrator_unknown)}</:details>
      </.notice>
      <.item_list>
        <.driver_choice
          :for={mod <- @orchestrators}
          id={"orchestrator-#{mod.driver_id()}"}
          driver={mod}
          icon="hero-cube"
          selected={@selected_orchestrator == mod.driver_id()}
          event="select_orchestrator"
        />
      </.item_list>
    </section>

    <section id="setup-gateways">
      <.section_heading title="Reverse proxy">
        <:actions>
          <span class="hl-subtle">Routes traffic to your apps via their domains on ports 80/443</span>
        </:actions>
      </.section_heading>
      <.item_list>
        <.driver_choice
          :for={mod <- @gateways}
          id={"gateway-#{mod.driver_id()}"}
          driver={mod}
          icon="hero-globe-alt"
          selected={@selected_gateway == mod.driver_id()}
          event="select_gateway"
        />
      </.item_list>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :driver, :atom, required: true, doc: "the driver module"
  attr :icon, :string, required: true
  attr :selected, :boolean, required: true
  attr :event, :string, required: true, doc: "pushed with the driver's id as `driver`"

  # One driver to choose from: Selected when it is the choice, otherwise a Choose button.
  defp driver_choice(assigns) do
    ~H"""
    <.list_item
      id={@id}
      tone="subtle"
      status={@driver.display_name()}
      status_icon={@icon}
    >
      <:title>{@driver.display_name()}</:title>
      <:sub>{@driver.description()}</:sub>
      <:actions>
        <div class="flex w-24 flex-none justify-end">
          <span :if={@selected} id={"#{@id}-selected"} class="hl-pill hl-primary">
            <span class="hl-dot"></span>Selected
          </span>
          <button
            :if={!@selected}
            id={"#{@id}-choose"}
            type="button"
            phx-click={@event}
            phx-value-driver={@driver.driver_id()}
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            Choose
          </button>
        </div>
      </:actions>
    </.list_item>
    """
  end

  defp format_docker_error({:connection_error, reason}),
    do: "Connection failed: #{inspect(reason)}"

  defp format_docker_error({:http_error, status, _}), do: "HTTP error: #{status}"
  defp format_docker_error(other), do: inspect(other)

  defp orchestrator_unknown_text({:unknown_orchestrator, _id, _valid}),
    do: "The recorded orchestrator names no driver. Choose the orchestrator this host runs."

  defp orchestrator_unknown_text(_reason),
    do:
      "The Docker daemon did not say whether this host is a Swarm manager. Choose the orchestrator it runs."

  defp orchestrator_unknown_detail({:unknown_orchestrator, _id, _valid} = reason),
    do: Homelab.Config.describe_orchestrator_error(reason)

  defp orchestrator_unknown_detail(reason), do: format_docker_error(reason)

  defp render_step4(assigns) do
    ~H"""
    <section class="hl-card">
      <.form
        for={@space_form}
        id="step4-form"
        phx-change="validate_space"
        phx-submit="create_space"
        class="hl-auth-body"
      >
        <.input
          field={@space_form[:name]}
          type="text"
          label="Space name"
          placeholder="My Production Apps"
          phx-blur="generate_slug"
        />
        <div>
          <.input
            field={@space_form[:slug]}
            type="text"
            label="Slug"
            placeholder="my-production-apps"
            class="hl-input hl-mono"
          />
          <p id="setup-slug-help" class="hl-help -mt-0.5 text-xs">
            Lowercase letters, numbers, and hyphens only.
          </p>
        </div>
      </.form>
    </section>
    """
  end

  defp build_callback_url(base_domain) do
    host = if base_domain != "" and base_domain != nil, do: base_domain, else: "localhost:4000"
    scheme = if host =~ "localhost", do: "http", else: "https"
    "#{scheme}://#{host}/auth/oidc/callback"
  end

  defp build_logout_url(base_domain) do
    host = if base_domain != "" and base_domain != nil, do: base_domain, else: "localhost:4000"
    scheme = if host =~ "localhost", do: "http", else: "https"
    "#{scheme}://#{host}"
  end

  defp render_step5(%{setup_refusal: refusal} = assigns) when is_binary(refusal) do
    ~H"""
    <.notice id="setup-not-completed" tone="error" title="Setup could not be marked complete">
      Sign-in is not switched on yet. {@setup_refusal}
    </.notice>
    """
  end

  defp render_step5(assigns) do
    ~H"""
    <.kv_card id="setup-complete" title="Setup complete" icon="hero-check">
      <.kv_row id="setup-complete-instance" label="Instance">{@instance_name}</.kv_row>
      <.kv_row id="setup-complete-domain" label="Domain">
        <span class="hl-mono">{@base_domain}</span>
      </.kv_row>
      <.kv_row :if={@created_space} id="setup-complete-space" label="First space">
        {@created_space.name}
      </.kv_row>
    </.kv_card>
    """
  end
end
