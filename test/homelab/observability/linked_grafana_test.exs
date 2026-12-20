defmodule Homelab.Observability.LinkedGrafanaTest do
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Mocks.DockerClient
  alias Homelab.Observability.{LinkedGrafana, StackRoles}

  setup :verify_on_exit!

  @data %{"container_path" => "/var/lib/grafana", "type" => "volume", "source" => "gfdata"}
  @sources "/etc/grafana/provisioning/datasources"
  @plugins StackRoles.grafana_plugins(nil)

  setup do
    Process.put(:docker_client, DockerClient)
    :ok
  end

  defp grafana(attrs) do
    {template, attrs} = Map.pop(Map.new(attrs), :template, %{})

    insert(
      :deployment,
      Map.merge(
        %{
          app_template:
            insert(
              :app_template,
              Map.merge(
                %{image: "grafana/grafana:13.0.2", volumes: [], default_env: %{}},
                template
              )
            ),
          tenant: insert(:tenant),
          volumes_override: [@data]
        },
        attrs
      )
    )
  end

  describe "changes/1" do
    test "adds the plugins and a volume for HIAB's data sources, beside what is there" do
      grafana = grafana(env_overrides: %{"GF_PLUGINS_PREINSTALL" => "a-panel", "TZ" => "UTC"})

      assert {:ok, changes} = LinkedGrafana.changes(grafana)

      assert changes == %{
               env_overrides: %{
                 "GF_PLUGINS_PREINSTALL" => "a-panel," <> @plugins,
                 "TZ" => "UTC"
               },
               volumes_override: [@data, %{"container_path" => @sources, "type" => "volume"}]
             }
    end

    test "keeps the plugins its template names" do
      grafana = grafana(template: %{default_env: %{"GF_PLUGINS_PREINSTALL" => "a-panel"}})

      assert {:ok, %{env_overrides: %{"GF_PLUGINS_PREINSTALL" => plugins}}} =
               LinkedGrafana.changes(grafana)

      assert plugins == "a-panel," <> @plugins
    end

    test "adds no volume where the app mounts its provisioning already" do
      for path <- ["/etc/grafana/provisioning", @sources, "/etc/grafana"] do
        mount = %{"container_path" => path, "type" => "bind", "source" => "/srv/grafana"}
        assert {:ok, changes} = LinkedGrafana.changes(grafana(volumes_override: [@data, mount]))
        refute is_map_key(changes, :volumes_override), path
      end
    end

    test "is nothing for one that was linked before" do
      grafana =
        grafana(
          env_overrides: %{"GF_PLUGINS_PREINSTALL" => @plugins},
          volumes_override: [@data, %{"container_path" => @sources, "type" => "volume"}]
        )

      assert LinkedGrafana.changes(grafana) == {:ok, %{}}
    end

    test "goes by the folders Grafana is told of" do
      grafana =
        grafana(
          env_overrides: %{"GF_PATHS_PROVISIONING" => "/conf", "GF_PATHS_DATA" => "/data/gf"},
          volumes_override: [%{@data | "container_path" => "/data"}]
        )

      assert LinkedGrafana.folder(grafana) == "/conf/datasources"
      assert {:ok, %{volumes_override: [_, added]}} = LinkedGrafana.changes(grafana)
      assert added["container_path"] == "/conf/datasources"
    end

    # A new container would be an empty Grafana.
    test "is refused when its data is in its container" do
      assert LinkedGrafana.changes(grafana(volumes_override: [])) == {:error, :data_in_container}

      for env <- [
            %{"GF_DATABASE_TYPE" => "postgres"},
            %{"GF_DATABASE_URL" => "mysql://gf@db/grafana"}
          ],
          do:
            assert(
              {:ok, _} =
                LinkedGrafana.changes(grafana(volumes_override: [], env_overrides: env))
            )

      sqlite = grafana(volumes_override: [], env_overrides: %{"GF_DATABASE_TYPE" => "sqlite3"})
      assert LinkedGrafana.changes(sqlite) == {:error, :data_in_container}
    end
  end

  describe "write/2" do
    defp expect_helper(upload) do
      test_pid = self()

      expect(DockerClient, :post, fn "/containers/create", body, _ ->
        send(test_pid, {:created, body})
        {:ok, %{"Id" => "helper"}}
      end)

      expect(DockerClient, :upload_archive, fn "helper", "/", tar ->
        {:ok, files} = :erl_tar.extract({:binary, tar}, [:memory])
        send(test_pid, {:written, files})
        upload
      end)

      expect(DockerClient, :delete, fn "/containers/helper" <> _, _ -> {:ok, ""} end)
    end

    # A folder that is mounted whole, and the folder of data sources mounted inside of it.
    test "goes into the innermost mount, through a container of the app's own image" do
      whole = %{
        "container_path" => "/etc/grafana/provisioning",
        "type" => "bind",
        "source" => "/srv/gf"
      }

      inner = %{"container_path" => @sources, "type" => "volume", "source" => "sources"}
      expect_helper(:ok)

      grafana =
        grafana(
          volumes_override: [whole, inner],
          image_override: "grafana/grafana-enterprise:13.1.0"
        )

      assert :ok = LinkedGrafana.write(grafana, [{"datasources/hiab.yaml", "x: 1"}])

      assert_received {:created, body}
      assert body["Image"] == "grafana/grafana-enterprise:13.1.0"

      assert body["HostConfig"]["Mounts"] == [
               %{"Type" => "volume", "Source" => "sources", "Target" => @sources}
             ]

      assert_received {:written, files}

      assert files == [
               {~c"etc/grafana/provisioning/datasources/hiab.yaml", "x: 1"}
             ]
    end

    test "says why it could not, and leaves no container behind" do
      mount = %{"container_path" => @sources, "type" => "volume"}
      expect_helper({:error, :enospc})

      assert LinkedGrafana.write(grafana(volumes_override: [mount]), [{"a", "b"}]) ==
               {:error, :enospc}

      assert LinkedGrafana.write(grafana([]), [{"a", "b"}]) ==
               {:error, {:config_not_mounted, @sources}}
    end
  end
end
