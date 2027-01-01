defmodule Homelab.ForwardAuthPathTest do
  @moduledoc """
  aut.hair answers Traefik's question about a request to anybody who asks it, so the path is
  refused from outside.
  """
  use ExUnit.Case, async: true

  alias Homelab.Infrastructure

  defp routers(yaml),
    do: Regex.scan(~r/^    (hiab-forward-auth-path\S*):\n      rule: '(.+)'$/m, yaml)

  test "the path is refused on the provider's host, over HTTP and HTTPS" do
    yaml = Infrastructure.forward_auth_path_yaml("auth.example.com")

    rule = "Host(`auth.example.com`) && PathRegexp(`(?i)outpost\\.goauthentik\\.io`)"
    assert [[_, tls, ^rule], [_, plain, ^rule]] = routers(yaml)
    assert tls != plain

    assert yaml =~ "- websecure"
    assert yaml =~ "- web\n"
    assert yaml =~ ~s(- "255.255.255.255/32")
  end

  # Traefik refuses a file whose `http` has nothing in it.
  test "without a host the file has comments only" do
    for line <- nil |> Infrastructure.forward_auth_path_yaml() |> String.split("\n", trim: true),
        do: assert(String.starts_with?(line, "#"))
  end
end
