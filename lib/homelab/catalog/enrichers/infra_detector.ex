defmodule Homelab.Catalog.Enrichers.InfraDetector do
  @moduledoc """
  Detects environment variables that relate to platform infrastructure
  (reverse proxy, app URL, OIDC, mail) and suggests auto-fill values
  derived from the system's actual configuration.
  """

  alias Homelab.Deployments.NetworkRange

  @profiles [
    %{
      id: :proxy,
      label: "Reverse Proxy",
      icon: "hero-shield-check",
      color: "info",
      description: "Proxy trust and forwarding headers",
      env_patterns: ~w(TRUSTED_PROXIES REAL_IP_FROM FORWARDED_FOR SET_REAL_IP_FROM PROXY_TRUSTED),
      resolver: :resolve_proxy
    },
    %{
      id: :app_url,
      label: "Application URL",
      icon: "hero-globe-alt",
      color: "primary",
      description: "Public URL the app is served at",
      env_patterns:
        ~w(APP_URL BASE_URL SITE_URL APPLICATION_URL NEXTAUTH_URL APP_DOMAIN HOSTNAME SERVER_URL),
      resolver: :resolve_app_url
    },
    %{
      id: :oidc,
      label: "OIDC / OAuth",
      icon: "hero-finger-print",
      color: "secondary",
      description: "Identity provider settings from your configured OIDC",
      env_patterns:
        ~w(OIDC_ OAUTH_ OPENID_ AUTH_OIDC AUTH_OAUTH AUTHENTIK_ AUTHELIA_ SOCIAL_AUTH AUTHENTICATION_BACKEND SSO_),
      resolver: :resolve_oidc
    },
    %{
      id: :mail,
      label: "Mail / SMTP",
      icon: "hero-envelope",
      color: "warning",
      description: "Outbound email configuration",
      env_patterns:
        ~w(MAIL_HOST MAIL_PORT MAIL_USERNAME MAIL_PASSWORD MAIL_FROM MAIL_ENCRYPTION SMTP_HOST SMTP_PORT SMTP_USER SMTP_PASSWORD SMTP_FROM EMAIL_HOST EMAIL_PORT),
      resolver: :resolve_mail
    },
    %{
      id: :timezone,
      label: "Timezone / Locale",
      icon: "hero-clock",
      color: "base-content/50",
      description: "System timezone and locale",
      env_patterns: ~w(TZ TIMEZONE LANG LC_ALL),
      resolver: :resolve_timezone
    }
  ]

  @doc """
  Analyzes env vars and returns a list of infrastructure suggestions.

  Each suggestion contains:
  - `:id` — atom like `:proxy`, `:app_url`, etc.
  - `:label` — human-readable name
  - `:icon`, `:color` — for UI rendering
  - `:matched_keys` — which env var keys triggered the match
  - `:fills` — map of env key => suggested value (only for keys that are empty)
  - `:all_fills` — map of env key => suggested value (for all matched keys)
  - `:description` — what this category is about

  Options:
  - `:domain` — the app's primary domain
  - `:oidc_discovery` — the configured issuer's discovery document: `{:ok, %OidcDiscovery{}}`,
    `{:error, reason}`, `:loading`, or nil when there is no issuer. Authorize keys are
    filled only from a fetched document.
  """
  def detect(env_vars, opts \\ []) when is_list(env_vars) do
    env_map = Map.new(env_vars, fn e -> {e["key"], e["value"]} end)
    domain = Keyword.get(opts, :domain, "")
    discovery = Keyword.get(opts, :oidc_discovery)

    @profiles
    |> Enum.map(fn profile -> {profile, match_keys(env_map, profile)} end)
    |> Enum.filter(fn {_, matched} -> matched != [] end)
    |> Enum.map(fn {profile, matched} ->
      all_fills = resolve(profile, matched, env_map, domain, discovery)
      fills = Map.filter(all_fills, fn {k, _v} -> blank?(env_map[k]) end)

      %{
        id: profile.id,
        label: profile.label,
        icon: profile.icon,
        color: profile.color,
        description: describe(profile, matched, discovery),
        matched_keys: matched,
        fills: fills,
        all_fills: all_fills
      }
    end)
    |> Enum.filter(fn s -> s.fills != %{} end)
  end

  defp resolve(%{id: :oidc}, matched, env_map, _domain, discovery),
    do: resolve_oidc(matched, env_map, discovery)

  defp resolve(profile, matched, env_map, domain, _discovery),
    do: apply(__MODULE__, profile.resolver, [matched, env_map, domain])

  defp describe(%{id: :oidc} = profile, matched, discovery) do
    if Enum.any?(matched, &authorize_key?/1) do
      case discovery do
        {:error, reason} ->
          profile.description <>
            " · authorize URL unknown: the issuer's discovery document #{discovery_error(reason)}"

        :loading ->
          profile.description <> " · reading the issuer's discovery document"

        _ ->
          profile.description
      end
    else
      profile.description
    end
  end

  defp describe(profile, _matched, _discovery), do: profile.description

  defp discovery_error({:http_error, status}), do: "returned HTTP #{status}"
  defp discovery_error({:connection_error, _}), do: "could not be reached"
  defp discovery_error(_), do: "could not be read"

  defp authorize_key?(key), do: Regex.match?(~r/AUTHORIZ(E|ATION)(_|$)/, String.upcase(key))

  defp match_keys(env_map, profile) do
    keys = Map.keys(env_map)

    Enum.filter(keys, fn key ->
      ukey = String.upcase(key)

      Enum.any?(profile.env_patterns, fn pattern ->
        String.starts_with?(ukey, pattern) or ukey == pattern
      end)
    end)
  end

  # -- Resolvers --

  @doc false
  def resolve_proxy(matched_keys, _env_map, _domain) do
    proxies = proxies(Homelab.Config.fetch_orchestrator())

    matched_keys
    |> Map.new(fn key ->
      ukey = String.upcase(key)

      value =
        cond do
          String.contains?(ukey, "TRUSTED_PROXIES") -> proxies.list
          String.contains?(ukey, "REAL_IP") -> proxies.one
          String.contains?(ukey, "FORWARDED") -> "X-Forwarded-For"
          true -> proxies.one
        end

      {key, value}
    end)
    |> Map.reject(fn {_key, value} -> value == nil end)
  end

  # Where Traefik reaches an app from, for a key that takes several ranges and one that
  # takes one. Docker chooses the addresses of a swarm's networks when it makes them. While
  # Docker does not say whether it is in a swarm, or the saved range is none, nothing is
  # known to suggest. Nothing is suggested either where a container of a space could be:
  # it could then pass itself off as Traefik.
  defp proxies({:error, _reason}), do: %{list: nil, one: nil}

  defp proxies({:ok, Homelab.Orchestrators.DockerSwarm}),
    do: %{list: "172.16.0.0/12,10.0.0.0/8,192.168.0.0/16", one: "172.16.0.0/12"}

  defp proxies({:ok, _engine}) do
    with nil <- NetworkRange.untrusted(),
         {:ok, %{apps: %{range: range}}} <- NetworkRange.halves(NetworkRange.get()) do
      %{list: range, one: range}
    else
      _untrusted_or_no_range -> %{list: nil, one: nil}
    end
  end

  @doc false
  def resolve_app_url(matched_keys, _env_map, domain) do
    url =
      if domain != nil and domain != "" do
        "https://#{domain}"
      else
        "https://app.homelab.local"
      end

    Map.new(matched_keys, fn key ->
      ukey = String.upcase(key)

      value =
        cond do
          String.contains?(ukey, "DOMAIN") or String.contains?(ukey, "HOSTNAME") ->
            String.replace_prefix(url, "https://", "")

          true ->
            url
        end

      {key, value}
    end)
  end

  # HIAB's own client ID and secret are never offered: an app needs its own client at
  # the provider, and the secret would sign in as HIAB.
  @doc false
  def resolve_oidc(matched_keys, _env_map, discovery) do
    issuer = Homelab.Settings.get("oidc_issuer") || ""

    urls = %{
      issuer: issuer,
      well_known: well_known_url(issuer),
      authorize: authorize_url(discovery)
    }

    matched_keys
    |> Map.new(fn key -> {key, oidc_value(String.upcase(key), urls)} end)
    |> Map.reject(fn {_k, v} -> v == "" end)
  end

  defp oidc_value(ukey, urls) do
    cond do
      String.contains?(ukey, ["DISCOVERY", "WELL_KNOWN"]) -> urls.well_known
      String.contains?(ukey, ["ISSUER", "PROVIDER_URL"]) -> urls.issuer
      String.contains?(ukey, ["REDIRECT", "CALLBACK"]) -> ""
      authorize_key?(ukey) -> urls.authorize
      true -> ""
    end
  end

  defp well_known_url(""), do: ""

  defp well_known_url(issuer),
    do: String.trim_trailing(issuer, "/") <> "/.well-known/openid-configuration"

  defp authorize_url({:ok, %{authorization_endpoint: endpoint}}) when is_binary(endpoint),
    do: endpoint

  defp authorize_url(_discovery), do: ""

  @doc false
  def resolve_mail(matched_keys, _env_map, _domain) do
    Map.new(matched_keys, fn key ->
      ukey = String.upcase(key)

      value =
        cond do
          String.contains?(ukey, "HOST") -> ""
          String.contains?(ukey, "PORT") -> "587"
          String.contains?(ukey, "ENCRYPTION") or String.contains?(ukey, "SECURE") -> "tls"
          String.contains?(ukey, "FROM") -> "noreply@homelab.local"
          true -> ""
        end

      {key, value}
    end)
    |> Map.reject(fn {_k, v} -> v == "" end)
  end

  @doc false
  def resolve_timezone(matched_keys, _env_map, _domain) do
    system_tz =
      case System.cmd("cat", ["/etc/timezone"], stderr_to_stdout: true) do
        {tz, 0} -> String.trim(tz)
        _ -> "UTC"
      end

    Map.new(matched_keys, fn key ->
      ukey = String.upcase(key)

      value =
        cond do
          ukey in ~w(TZ TIMEZONE) -> system_tz
          ukey == "LANG" -> "en_US.UTF-8"
          ukey == "LC_ALL" -> "en_US.UTF-8"
          true -> system_tz
        end

      {key, value}
    end)
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
end
