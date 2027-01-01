defmodule HomelabWeb.ProviderLive.Unlink do
  @moduledoc """
  Unlinking the sign-in provider: what that means, and what to do when the provider does not
  delete what HIAB made there. Setup and Settings both have it.

  A page attaches it in `mount/3`, which adds the assign `provider_unlink`, nil until it is
  opened, and handles its events.
  """
  use HomelabWeb, :html

  import HomelabWeb.ProviderLive.Link, only: [apps: 1]
  import Phoenix.LiveView, only: [attach_hook: 4, start_async: 3]

  alias Homelab.{Audit, SignInProvider}

  @doc """
  Attaches it to a page. `unlinked` is given the socket once there is no provider, with the
  sentence that says so, and returns the socket.
  """
  def attach(socket, unlinked) do
    socket
    |> assign(:provider_unlink, nil)
    |> attach_hook(:provider_unlink, :handle_event, &event/3)
    |> attach_hook(:provider_unlink, :handle_async, &async(&1, &2, &3, unlinked))
  end

  defp event("open_provider_unlink", _params, socket) do
    unlink =
      if provider = SignInProvider.current(),
        do: %{
          provider: provider,
          app: provider["deployment_id"] && app(provider["deployment_id"]),
          on_sso: length(SignInProvider.running_apps()),
          bound: if(provider["forward_auth"]["made"], do: nil, else: 0),
          busy?: false,
          error: nil
        }

    {:halt, socket |> assign(:provider_unlink, unlink) |> ask_bindings(unlink)}
  end

  defp event(event, _params, %{assigns: %{provider_unlink: unlink}} = socket)
       when event in ~w(close_provider_unlink unlink_provider) and
              (is_nil(unlink) or unlink.busy?),
       do: {:halt, socket}

  defp event("close_provider_unlink", _params, socket),
    do: {:halt, assign(socket, :provider_unlink, nil)}

  # It outlives the page: stopped halfway, HIAB would use what it has deleted there.
  defp event("unlink_provider", params, socket) do
    user = socket.assigns[:current_user]
    name = SignInProvider.name(socket.assigns.provider_unlink.provider)
    leave? = params["leave"] == "true"

    {:halt,
     socket
     |> update(:provider_unlink, &%{&1 | busy?: true})
     |> start_async(:provider_unlink, fn ->
       Homelab.Workers.TaskSupervisor
       |> Task.Supervisor.async_nolink(fn -> unlink(name, leave?, user) end)
       |> Task.await(:infinity)
     end)}
  end

  defp event(_event, _params, socket), do: {:cont, socket}

  defp ask_bindings(socket, %{bound: nil, provider: provider}),
    do: start_async(socket, :provider_bindings, fn -> SignInProvider.bindings(provider) end)

  defp ask_bindings(socket, _nothing_to_ask), do: socket

  defp app(id) do
    case Homelab.Deployments.get_deployment(id) do
      {:ok, app} -> app
      {:error, :not_found} -> nil
    end
  end

  defp unlink(name, leave?, user) do
    with :ok <- SignInProvider.unlink(leave: leave?) do
      {:ok, _} =
        Audit.log("sign_in_provider.unlink", "auth", nil,
          user_id: user && user.id,
          metadata: %{message: "Unlinked #{name}"}
        )

      {:ok, name}
    end
  end

  defp async(:provider_unlink, {:ok, {:ok, name}}, socket, unlinked) do
    {:halt,
     socket |> assign(:provider_unlink, nil) |> unlinked.("#{name} is unlinked. It still runs.")}
  end

  defp async(:provider_unlink, result, socket, _unlinked) do
    {:halt,
     update(socket, :provider_unlink, fn
       nil -> nil
       unlink -> %{unlink | busy?: false, error: why(result, unlink.provider)}
     end)}
  end

  # The dialog may be closed by then. What is not known is said in it.
  defp async(:provider_bindings, result, socket, _unlinked) do
    bound =
      case result do
        {:ok, {:ok, count}} -> count
        _not_told -> :unknown
      end

    {:halt, update(socket, :provider_unlink, &(&1 && %{&1 | bound: bound}))}
  end

  defp async(_name, _result, socket, _unlinked), do: {:cont, socket}

  defp why({:ok, {:error, reason}}, provider),
    do: SignInProvider.describe(reason, SignInProvider.name(provider))

  # The reason can have the token in it.
  defp why({:exit, _reason}, _provider),
    do: "It stopped unexpectedly. HIAB's log has the reason."

  # -- the dialog --

  attr :unlink, :map, required: true, doc: "the assign `provider_unlink`"

  def unlink_dialog(assigns) do
    assigns =
      assign(assigns,
        name: SignInProvider.name(assigns.unlink.provider),
        active?: SignInProvider.active?(assigns.unlink.provider),
        password?: SignInProvider.admin_password(assigns.unlink.provider) != nil
      )

    ~H"""
    <.dialog
      id="unlink-provider-dialog"
      icon="hero-link-slash"
      title={"Unlink #{@name}?"}
      sub={keeps_running(@name, @unlink.app)}
      size="lg"
      on_cancel="close_provider_unlink"
    >
      <div class="flex flex-col gap-4">
        <.kv_card id="unlink-provider-consequences" title="On unlink">
          <.kv_row id="unlink-provider-sso" label="Apps on SSO">
            {on_sso(@name, @unlink.on_sso)}
          </.kv_row>
          <.kv_row id="unlink-provider-sign-in" label="HIAB sign-in">
            {if @active?,
              do: "Stays at #{@name}, with the client it has",
              else: "Stays as it is. The client HIAB made is deleted"}
          </.kv_row>
        </.kv_card>
        <.notice
          :if={@unlink.bound != 0}
          id="unlink-provider-bindings"
          tone="warning"
          title={"#{@name} forgets who may open the apps on SSO"}
        >
          {bound(@unlink.bound, @name)} Unlinking deletes that application, and them with it. When
          you link {@name} again, everybody with an account there can open every app on SSO, until
          you bind them again.
        </.notice>
        <.notice
          :if={@password?}
          id="unlink-provider-password"
          tone="warning"
          title={"Write down #{@name}'s first password"}
        >
          HIAB forgets it, and nothing else has it.
        </.notice>
        <.notice
          :if={@unlink.error}
          id="unlink-provider-error"
          tone="error"
          title={"#{@name} is still linked"}
        >
          {@unlink.error}
        </.notice>
      </div>
      <:actions>
        <button
          id="unlink-provider-cancel"
          type="button"
          class="hl-btn"
          phx-click="close_provider_unlink"
          disabled={@unlink.busy?}
        >
          Keep it
        </button>
        <button
          :if={@unlink.error}
          id="unlink-provider-leave"
          type="button"
          class="hl-btn hl-btn-secondary"
          phx-click="unlink_provider"
          phx-value-leave="true"
          disabled={@unlink.busy?}
        >
          Go on and leave it there
        </button>
        <button
          id="unlink-provider-confirm"
          type="button"
          class="hl-btn hl-btn-confirm"
          phx-click="unlink_provider"
          disabled={@unlink.busy?}
        >
          {cond do
            @unlink.busy? -> "Unlinking…"
            @unlink.error -> "Try again"
            true -> "Unlink #{@name}"
          end}
        </button>
      </:actions>
    </.dialog>
    """
  end

  @doc "That the provider goes on running, and where when it is an app here."
  def keeps_running(name, nil), do: "#{name} keeps running."
  def keeps_running(name, app), do: "#{name} keeps running in #{app.tenant.name}."

  defp bound(nil, name),
    do: "HIAB is asking #{name} what is bound to its application HIAB apps."

  defp bound(:unknown, name) do
    "HIAB could not see whether policies, groups or people are bound to the application HIAB " <>
      "apps at #{name}."
  end

  defp bound(1, name),
    do: "1 policy, group or person is bound to the application HIAB apps at #{name}."

  defp bound(count, name) do
    "#{count} policies, groups or people are bound to the application HIAB apps at #{name}."
  end

  defp on_sso(_name, 0), do: "None"

  # A container keeps the address it was deployed with.
  defp on_sso(name, count) do
    "#{apps(count)}. Each asks #{name} until its next deploy. After that nobody can open it, " <>
      "until there is another provider"
  end
end
