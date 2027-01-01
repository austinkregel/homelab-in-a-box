defmodule Homelab.Infrastructure.ClosedRoutesTest do
  @moduledoc """
  What HIAB has Traefik answer 503 for. `RouteIsolationDaemonTest` asks a real Traefik.
  """
  use ExUnit.Case, async: true

  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Infrastructure.ClosedRoutes

  @host "Host(`example.com`)"

  # The routers of a container with the routes `rules`, a map of router name => rule.
  defp routers(rules, labels \\ %{}) do
    rules
    |> Enum.flat_map(fn {name, rule} ->
      prefix = "traefik.http.routers.#{name}."

      [
        {prefix <> "rule", rule},
        {prefix <> "entrypoints", "websecure"},
        {prefix <> "tls", "true"},
        {prefix <> "service", name}
      ]
    end)
    |> Map.new()
    |> Map.merge(labels)
    |> SpecBuilder.http_routers()
  end

  defp docker(routers), do: Enum.map(routers, &{"docker", &1})

  # Every router of the file, as name => {rule, priority, service}.
  defp written(closed, others) do
    yaml = ClosedRoutes.yaml(closed, others)

    for [_, name, rule, priority, service] <-
          Regex.scan(
            ~r/^    (\S+):\n      rule: (.+)\n      priority: (\d+)\n      service: (.+)$/m,
            yaml
          ),
        into: %{},
        do: {name, {Jason.decode!(rule), String.to_integer(priority), service}}
  end

  test "has one router for each rule, one above the app's, with no server" do
    closed =
      routers(%{"b" => "Host(`b.example.test`)"}) ++
        routers(%{"b" => "Host(`b.example.test`)"}) ++
        for(
          router <- routers(%{"a" => ~S[Host(`a.example.test`) && Path("/x")]}),
          do: %{router | entry_points: [], tls?: false}
        )

    assert ClosedRoutes.yaml(closed, []) == ~S"""
           http:
             routers:
               hiab-closed-0:
                 rule: "Host(`a.example.test`) && Path(\"/x\")"
                 priority: 37
                 service: hiab-closed
                 middlewares: ["hiab-closed"]
               hiab-closed-1:
                 rule: "Host(`b.example.test`)"
                 priority: 23
                 service: hiab-closed
                 middlewares: ["hiab-closed"]
                 tls: {}
                 entryPoints: ["websecure"]
             middlewares:
               hiab-closed:
                 headers:
                   customResponseHeaders:
                     x-hiab-hold: "closed"
             services:
               hiab-closed:
                 loadBalancer:
                   servers: []
           """
  end

  test "has no router when nothing is closed" do
    others = docker(routers(%{"a" => @host}))
    assert ClosedRoutes.yaml([], others) == "# No app is closed.\n"
  end

  # Traefik's own count.
  test "counts a path in bytes, and takes a priority that a router has" do
    path = @host <> " && PathPrefix(`/cafééé`)"
    assert String.length(path) == 44
    assert %{"hiab-closed-0" => {^path, 48, _}} = written(routers(%{"a" => path}), [])

    priority = "traefik.http.routers.a.priority"
    assert [%{priority: 900}] = routers(%{"a" => @host}, %{priority => "900"})
    assert [%{priority: 19}] = routers(%{"a" => @host}, %{priority => "0"})
  end

  test "leaves another app's longer path of the same host alone" do
    others = docker(routers(%{"matrix" => @host <> " && PathPrefix(`/.well-known/matrix`)"}))

    assert written(routers(%{"landing" => @host}), others) ==
             %{"hiab-closed-0" => {@host, 20, "hiab-closed"}}
  end

  describe "another app's router one byte longer than a closed one" do
    @a @host <> " && PathPrefix(`/a`)"
    @ab @host <> " && PathPrefix(`/ab`)"
    @abc @host <> " && PathPrefix(`/abc`)"

    test "is repeated one higher, with its service and middlewares" do
      middlewares = %{
        "traefik.http.routers.other-ab.middlewares" => "other-auth,hiab-internal-tls@file"
      }

      others = docker(routers(%{"other-ab" => @ab}, middlewares))
      yaml = ClosedRoutes.yaml(routers(%{"landing-a" => @a}), others)

      assert yaml =~ """
                 hiab-kept-0:
                   rule: "#{@ab}"
                   priority: #{byte_size(@ab) + 1}
                   service: "other-ab@docker"
                   middlewares: ["other-auth@docker","hiab-internal-tls@file"]
                   tls: {}
                   entryPoints: ["websecure"]
             """
    end

    test "is repeated for a Swarm service from that provider" do
      others = Enum.map(routers(%{"other-ab" => @ab}), &{"swarm", &1})

      assert %{"hiab-kept-0" => {@ab, _, ~S("other-ab@swarm")}} =
               written(routers(%{"landing-a" => @a}), others)
    end

    # The repeated one would be equal to the next.
    test "takes those with it that are one longer than that" do
      others = docker(routers(%{"other-abc" => @abc, "other-ab" => @ab}))
      written = written(routers(%{"landing-a" => @a}), others)

      assert {@ab, ab, _} = written["hiab-kept-0"]
      assert {@abc, abc, _} = written["hiab-kept-1"]
      assert {_, a, _} = written["hiab-closed-0"]
      assert [a, ab, abc] == Enum.sort(Enum.uniq([a, ab, abc]))
    end

    test "is not repeated when it is for another host, or is closed itself" do
      elsewhere = "Host(`example.org`) && PathPrefix(`/ab`)"
      assert byte_size(elsewhere) == byte_size(@ab)
      closed = routers(%{"landing-a" => @a})

      assert written(closed, docker(routers(%{"x" => elsewhere}))) == written(closed, [])

      both = routers(%{"landing-a" => @a, "landing-ab" => @ab})
      assert written(both, docker(routers(%{"old-ab" => @ab}))) == written(both, [])
    end

    # Of a container that HIAB did not make.
    test "is repeated when its rule does not say for which host it is" do
      length = byte_size(@a) + 1

      for rule <- [
            "PathPrefix(`/b`)",
            "!Host(`example.org`)",
            "Host(`example.org`) || HostRegexp(`^exam.+$`)"
          ] do
        [router] = routers(%{"x" => rule})
        others = docker([%{router | priority: length}])

        assert %{"hiab-kept-0" => {^rule, _, _}} =
                 written(routers(%{"landing-a" => @a}), others)
      end
    end
  end
end
