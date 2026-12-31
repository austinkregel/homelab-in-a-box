defmodule Homelab.Networking.ProviderError do
  @moduledoc """
  What a DNS provider answered, as a sentence for the operator. It names the provider and
  gives the provider's own reason.
  """

  @doc "`reason`, as `provider` returned it from one of its `DnsProvider` callbacks."
  @spec sentence(module(), term()) :: String.t()
  def sentence(provider, reason), do: describe(provider.display_name(), reason)

  defp describe(name, {:api_error, status, body}) do
    case message(body) do
      nil -> "#{name} answered #{status}"
      message -> "#{name} answered #{status}: #{message}"
    end
  end

  defp describe(name, {:connection_error, reason}),
    do: "#{name} could not be reached: #{cause(reason)}"

  defp describe(name, {:list_failed, reason}),
    do: "#{describe(name, reason)} (while listing its records)"

  defp describe(name, :not_configured), do: "#{name} has no address or credentials"

  defp describe(name, {:unsupported_record_type, type}),
    do: "HIAB does not write #{type} records to #{name}"

  defp describe(name, {:unifi_legacy_type, type}),
    do: "HIAB does not write #{type} records to #{name} through its legacy API"

  defp describe(name, {:unifi_site_not_found, site, sites}),
    do: "#{name} has no site #{site}. It has #{Enum.join(sites, ", ")}"

  defp describe(name, {:unifi_version_unknown, reason}),
    do: "#{describe(name, reason)} (while asking which version it runs)"

  defp describe(name, {:unexpected_answer, answer}),
    do: "#{name} answered something HIAB does not understand: #{message(answer)}"

  defp describe(name, :no_record_id_returned), do: "#{name} did not say which record it wrote"
  defp describe(name, reason), do: "#{name}: #{cause(reason)}"

  defp cause(exception) when is_exception(exception), do: Exception.message(exception)
  defp cause(reason) when is_binary(reason), do: reason
  defp cause(reason), do: inspect(reason)

  # Where Cloudflare, UniFi's two APIs and Pi-hole put the reason.
  defp message(%{"errors" => [%{"message" => message} | _]}), do: message
  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(%{"meta" => %{"msg" => message}}), do: message
  defp message(%{"error" => %{"message" => message}}), do: message
  defp message(body) when body in [nil, ""] or body == %{}, do: nil
  defp message(body) when is_binary(body), do: String.slice(body, 0, 150)
  defp message(body), do: body |> inspect() |> String.slice(0, 150)
end
