defmodule HomelabWeb.ProviderLive.Certificate do
  @moduledoc """
  Whether HIAB has a certificate, for the parts of a page about a sign-in provider that need
  to know: nobody can sign in there without one. Setup and Settings both have it.

  Finding out takes a TLS handshake and a DNS lookup, so it is asked beside the page, and
  again while the page is open until there is one. A page attaches it in `mount/3`, which
  adds the assign `provider_certificate`: what `Homelab.SignInProvider.certificates/0`
  returned, or nil before that.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, start_async: 3]

  alias Homelab.SignInProvider

  @ask_again_ms 30_000

  @doc "Attaches it to a page. `shown?` is given the socket, and says whether the page needs it."
  def attach(socket, shown?) do
    socket
    |> assign(:provider_certificate, nil)
    |> attach_hook(:provider_certificate, :handle_async, &async/3)
    |> attach_hook(:provider_certificate, :handle_info, &info(&1, &2, shown?))
  end

  @doc "Asks it now."
  def ask(socket) do
    if connected?(socket),
      do: start_async(socket, :provider_certificate, &SignInProvider.certificates/0),
      else: socket
  end

  defp async(:provider_certificate, {:ok, certificate}, socket) do
    if certificate != {:ok, :there},
      do: Process.send_after(self(), :ask_certificate, @ask_again_ms)

    {:halt, assign(socket, :provider_certificate, certificate)}
  end

  # The reason is in the log.
  defp async(:provider_certificate, {:exit, _reason}, socket), do: {:halt, socket}
  defp async(_name, _result, socket), do: {:cont, socket}

  defp info(:ask_certificate, socket, shown?),
    do: {:halt, if(shown?.(socket), do: ask(socket), else: socket)}

  defp info(_message, socket, _shown?), do: {:cont, socket}
end
