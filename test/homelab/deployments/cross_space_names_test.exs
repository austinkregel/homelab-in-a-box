defmodule Homelab.Deployments.CrossSpaceNamesTest do
  @moduledoc """
  Which apps name an app of another space in their settings, by a name that Docker resolves
  on the network they share.
  """
  use Homelab.DataCase, async: true

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{CrossSpaceNames, Environment, EnvVar}

  @network "shared"

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    %{media: insert(:tenant, slug: "media"), home: insert(:tenant, slug: "home")}
  end

  defp app(tenant, slug, template \\ [], attrs \\ []) do
    template =
      insert(
        :app_template,
        [slug: slug, name: slug, default_env: %{}, required_env: []] ++ template
      )

    insert(
      :deployment,
      [tenant: tenant, app_template: template, external_id: "c-#{slug}", status: :running] ++
        attrs
    )
  end

  # The links between the apps, all on the network, as `{who names, whom, by which name}`.
  # `running` is what Docker says of a container beyond its name, by app.
  defp named(apps, running \\ %{}) do
    {:ok, links} = links(apps, running)

    for {id, %{names: names}} <- links, {other, name} <- names do
      assert Enum.any?(links[other.id].named_by, fn {by, as} -> {by.id, as} == {id, name} end)
      {id, other.id, name}
    end
  end

  defp links(apps, running \\ %{}) do
    containers = Map.new(apps, &{&1.external_id, Map.get(running, &1.id, %{})})

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/containers/json?" <> _, _opts ->
        {:ok, for({id, _} <- containers, do: %{"Id" => id})}

      "/services", _opts ->
        {:error, {:http_error, 503, %{"message" => "not a swarm manager"}}}

      "/containers/" <> rest, _opts ->
        container = containers[String.trim_trailing(rest, "/json")]
        endpoint = %{"Aliases" => container[:aliases] || [], "DNSNames" => nil}

        {:ok,
         %{
           "Name" => "/anything",
           "Config" => %{"Env" => container[:env] || [], "Cmd" => nil, "Entrypoint" => nil},
           "NetworkSettings" => %{"Networks" => %{@network => endpoint}}
         }}
    end)

    apps
    |> Enum.map(&Deployments.get_deployment!(&1.id))
    |> CrossSpaceNames.links(@network)
  end

  describe "an app names another" do
    for text <- [
          "homelab_media_web",
          "http://homelab_media_web:80/api",
          "https://user:secret@homelab_media_web/",
          "tcp://homelab_media_web.",
          "HOMELAB_MEDIA_WEB:8000",
          "one:1,homelab_media_web:2",
          "homelab_media_web.shared:80",
          "--upstream=homelab_media_web:80"
        ] do
      test "in its environment, as in #{text}", ctx do
        web = app(ctx.media, "web")
        naming = app(ctx.home, "checker", default_env: %{"UPSTREAM" => unquote(text)})
        assert [{id, other, "homelab_media_web" <> _}] = named([web, naming])
        assert {id, other} == {naming.id, web.id}
      end
    end

    test "in a variable of its own, its command or its entrypoint", ctx do
      web = app(ctx.media, "web")
      env = app(ctx.home, "env")
      :ok = Environment.apply(env, [{:put, "UPSTREAM", "homelab_media_web", []}])
      command = app(ctx.home, "command", command: ["run", "--to", "homelab_media_web:80"])
      entry = app(ctx.home, "entry", entrypoint: ["wait-for", "homelab_media_web"])
      override = app(ctx.home, "over", [], command_override: ["ping", "homelab_media_web"])

      apps = [env, command, entry, override]

      assert [web | apps] |> named() |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
               Enum.map(apps, & &1.id)
    end

    test "by an alias that Docker resolves on this network", ctx do
      web = app(ctx.media, "web")
      naming = app(ctx.home, "checker", default_env: %{"UPSTREAM" => "http://frontend/"})

      assert named([web, naming]) == []

      assert named([web, naming], %{web.id => %{aliases: ["Frontend"]}}) ==
               [{naming.id, web.id, "frontend"}]
    end

    test "when an app behind it in its network does", ctx do
      web = app(ctx.media, "web")
      vpn = app(ctx.home, "vpn")

      app(ctx.home, "behind", [default_env: %{"UPSTREAM" => "homelab_media_web"}],
        network_parent_id: vpn.id
      )

      assert named([web, vpn]) == [{vpn.id, web.id, "homelab_media_web"}]
    end

    test "that has left the network", ctx do
      web = app(ctx.media, "web")
      naming = app(ctx.home, "checker", default_env: %{"UPSTREAM" => "homelab_media_web"})
      assert {:ok, links} = links([naming])
      assert [{other, "homelab_media_web"}] = links[naming.id].names
      assert other.id == web.id
    end
  end

  describe "an app does not name another" do
    for text <- [
          "homelab_media_webhooks",
          "my-homelab_media_web",
          "homelab_media_web.example.com",
          "/data/homelab_media_web",
          "https://example.com/homelab_media_web/x",
          "homelab_media_web@example.com",
          "https://homelab_media_web:x@example.com/"
        ] do
      test "with #{text}", ctx do
        web = app(ctx.media, "web")
        naming = app(ctx.home, "checker", default_env: %{"UPSTREAM" => unquote(text)})
        assert named([web, naming]) == []
      end
    end

    test "of its own space", ctx do
      web = app(ctx.media, "web")
      naming = app(ctx.media, "checker", default_env: %{"UPSTREAM" => "homelab_media_web"})
      assert named([web, naming]) == []
    end

    test "by an alias that one of its own space has as well", ctx do
      web = app(ctx.media, "web")
      own = app(ctx.home, "db", network_aliases: ["db"])
      naming = app(ctx.home, "checker", default_env: %{"DB_HOST" => "db"})
      assert named([web, own, naming], %{web.id => %{aliases: ["db"]}}) == []
    end

    test "with an environment that cannot be decrypted", ctx do
      web = app(ctx.media, "web")
      env = %{"UPSTREAM" => "homelab_media_web"}
      sealed = %EnvVar{key: "KEY", value: "from-another-key", origin: :platform}
      naming = app(ctx.home, "checker", [default_env: env], env_vars: [sealed])
      assert named([web, naming]) == []
    end
  end

  test "a name that only the running container has keeps the other one", ctx do
    web = app(ctx.media, "web")
    naming = app(ctx.home, "checker")

    assert {:ok, links} =
             links([web, naming], %{naming.id => %{env: ["UPSTREAM=homelab_media_web"]}})

    assert [{by, "homelab_media_web"}] = links[web.id].named_by
    assert by.id == naming.id
    refute Map.has_key?(links, naming.id)
  end

  test "is an error when Docker does not answer", ctx do
    web = app(ctx.media, "web")
    stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, :timeout} end)
    assert {:error, _} = CrossSpaceNames.links([web], @network)
  end
end
