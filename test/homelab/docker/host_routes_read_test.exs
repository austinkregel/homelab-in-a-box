defmodule Homelab.Docker.HostRoutesReadTest do
  @moduledoc """
  The helper container that reads the host's routes: how long it is waited for, and that none
  is left.
  """

  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Homelab.Backups.Instance.Database
  alias Homelab.Docker.{HelperContainer, HostRoutes}
  alias Homelab.Mocks.DockerClient
  alias Homelab.Networking.Cidr
  alias Homelab.StackDaemon

  @moduletag :capture_log

  setup :set_mox_global

  # A daemon that holds `containers`, id => labels as a filter names them. The one created
  # is named "new".
  setup do
    StackDaemon.put_env(:docker_client, DockerClient)
    {:ok, containers} = Agent.start_link(fn -> %{} end)

    stub(DockerClient, :get, fn
      "/images/" <> _, _opts -> {:ok, %{}}
      "/containers/json?all=true&filters=" <> filters, _opts -> {:ok, listed(containers, filters)}
      "/containers/new/logs?" <> _, _opts -> {:ok, "10.0.0.0/8 dev eth0\r\n"}
    end)

    answers(containers, fn -> {:ok, %{"StatusCode" => 0}} end)
    stub(DockerClient, :upload_archive, fn "new", "/", _tar -> :ok end)

    stub(DockerClient, :delete, fn "/containers/" <> rest, _opts ->
      [id, _query] = String.split(rest, "?")
      Agent.update(containers, &Map.delete(&1, id))
      {:ok, ""}
    end)

    %{containers: containers}
  end

  # `ends` answers the question when the helper has ended.
  defp answers(containers, ends) do
    stub(DockerClient, :post, fn
      "/containers/create", %{"Labels" => labels}, _opts ->
        put(containers, "new", labels)
        {:ok, %{"Id" => "new"}}

      "/containers/new/wait", _body, _opts ->
        ends.()

      "/containers/new/" <> _stop_or_start, _body, _opts ->
        {:ok, ""}
    end)
  end

  defp put(containers, id, labels) do
    labels = for {name, value} <- labels, do: "#{name}=#{value}"
    Agent.update(containers, &Map.put(&1, id, labels))
  end

  defp listed(containers, filters) do
    %{"label" => wanted} = filters |> URI.decode_www_form() |> Jason.decode!()

    for {id, labels} <- Agent.get(containers, & &1), wanted -- labels == [], do: %{"Id" => id}
  end

  defp ids(containers), do: Agent.get(containers, &Map.keys/1)

  test "has the routes, and its helper is gone", %{containers: containers} do
    assert {:ok, [route]} = HostRoutes.read()
    assert Cidr.to_string(route.block) == "10.0.0.0/8"
    assert ids(containers) == []
  end

  test "a helper that does not end is given up, and is gone too", %{containers: containers} do
    StackDaemon.put_env(:host_routes_within_ms, 50)
    answers(containers, fn -> receive do: (:never -> :ok) end)

    assert HostRoutes.read() == {:error, {:no_answer_within, 50}}
    assert ids(containers) == []
  end

  describe "a helper that was left because HIAB was killed" do
    setup %{containers: containers} do
      put(containers, "left", HelperContainer.labels("host-routes"))
      put(containers, "copies", HelperContainer.labels("migrate"))

      other = %{Database.connection() | database: "another_hiab"}
      put(containers, "of-another-hiab", HelperContainer.labels("host-routes", other))
      %{kept: ["copies", "of-another-hiab"]}
    end

    test "is removed when HIAB starts, and no other container is", ctx do
      assert :ok = HostRoutes.remove_left()
      assert ids(ctx.containers) == ctx.kept
    end

    test "is removed by the next read", ctx do
      assert {:ok, [_route]} = HostRoutes.read()
      assert ids(ctx.containers) == ctx.kept
    end

    test "does not keep the routes from being read when Docker cannot remove it", ctx do
      busy = {:error, {:http_error, 500, %{"message" => "device or resource busy"}}}
      stub(DockerClient, :delete, fn "/containers/" <> _, _opts -> busy end)

      log = capture_log(fn -> assert {:ok, [_route]} = HostRoutes.read() end)

      assert log =~ "device or resource busy"
      assert "left" in ids(ctx.containers)
    end
  end

  test "HIAB starts though Docker does not say which helpers are left" do
    stub(DockerClient, :get, fn _path, _opts -> {:error, {:connection_error, :timeout}} end)
    assert :ok = HostRoutes.remove_left()
  end
end
