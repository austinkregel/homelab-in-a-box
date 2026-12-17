defmodule HomelabWeb.ContainersRedesignTest do
  @moduledoc """
  The Containers page on the design system: each state it renders (loading, a daemon that
  will not answer, an empty tab, the list) by element id, and none of it with a daisyUI class.
  """

  use HomelabWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias HomelabWeb.DaisyClasses

  setup :set_mox_global

  setup do
    Application.put_env(:homelab, :adoption_root, "/srv/homelab")
    Homelab.Settings.evict("adoption_root")

    previous_client = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

    on_exit(fn ->
      Application.delete_env(:homelab, :adoption_root)
      Homelab.Settings.evict("adoption_root")
      Application.put_env(:homelab, :docker_client, previous_client)
    end)

    :ok
  end

  @system %{"homelab.system" => "true", "homelab.system.role" => "reverse-proxy"}
  @managed %{"homelab.managed" => "true"}

  defp inspect_body(opts) do
    %{
      "Id" => opts[:id],
      "Name" => "/" <> opts[:name],
      "State" => %{"Status" => opts[:state] || "running"},
      "Config" => %{
        "Image" => opts[:image] || "example:latest",
        "Labels" => opts[:labels] || %{}
      },
      "HostConfig" => %{"RestartPolicy" => %{"Name" => "unless-stopped"}},
      "Mounts" => opts[:mounts] || []
    }
  end

  defp bind(source, target, rw \\ true),
    do: %{"Type" => "bind", "Source" => source, "Destination" => target, "RW" => rw}

  defp named_volume(name, target),
    do: %{
      "Type" => "volume",
      "Name" => name,
      "Source" => "/var/lib/docker/volumes/#{name}/_data",
      "Destination" => target,
      "RW" => true
    }

  defp stub_daemon(containers) do
    stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
      if String.starts_with?(path, "/containers/json") do
        {:ok, Enum.map(containers, &%{"Id" => &1[:id]})}
      else
        inspect_one(containers, path)
      end
    end)

    :ok
  end

  defp inspect_one(containers, path) do
    id = path |> String.split("/") |> Enum.at(2)

    case Enum.find(containers, &(&1[:id] == id)) do
      nil -> {:error, {:not_found, path}}
      container -> {:ok, inspect_body(container)}
    end
  end

  # One of each kind the page tells apart: importable, out of scope, managed, this app's own,
  # and the states a row's status icon distinguishes.
  defp mixed_daemon do
    stub_daemon([
      [
        id: "aaa111",
        name: "adguard-home",
        image: "adguard/adguardhome:v0.107.59",
        mounts: [bind("/srv/homelab/adguard", "/opt/adguardhome/conf")]
      ],
      [
        id: "bbb222",
        name: "minecraft",
        state: "exited",
        image: "itzg/minecraft-server:java21",
        mounts: [named_volume("mc", "/data")]
      ],
      [
        id: "ccc333",
        name: "nginx-test",
        state: "created",
        image: "nginx:1.27-alpine",
        mounts: [bind("/mnt/nas/www", "/usr/share/nginx/html", false)]
      ],
      [id: "ddd444", name: "paused-thing", state: "paused"],
      [id: "mmm555", name: "plex", labels: @managed],
      [id: "sss666", name: "homelab-traefik", labels: @system]
    ])
  end

  defp assert_no_daisy(html), do: assert(DaisyClasses.find(html) == [])

  defp text(view, selector), do: view |> element(selector) |> render() |> strip()

  defp strip(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  describe "loading" do
    test "the first render shows the scan in progress and no counts", %{conn: conn} do
      stub_daemon([])

      html = conn |> get(~p"/containers") |> html_response(200)
      doc = LazyHTML.from_document(html)

      assert LazyHTML.query(doc, "#containers-loading[role=status]") |> Enum.count() == 1
      assert LazyHTML.query(doc, "#containers-rescan[disabled]") |> Enum.count() == 1
      assert LazyHTML.query(doc, "#containers-total") |> Enum.empty?()

      assert doc |> LazyHTML.query("#containers-tab-all") |> LazyHTML.text() |> String.trim() ==
               "All"

      assert LazyHTML.query(doc, "#containers-list") |> Enum.empty?()
      assert LazyHTML.query(doc, "#containers-empty") |> Enum.empty?()
      assert_no_daisy(html)
    end
  end

  describe "the list" do
    test "the header counts every container on the daemon", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers")

      assert text(view, "#containers-total") == "6 containers"
      assert text(view, "#containers-running") == "3 running"
      assert text(view, "#containers-stopped") == "1 stopped"
      refute has_element?(view, "#containers-loading")
      refute has_element?(view, "#containers-rescan[disabled]")
      assert_no_daisy(render(view))
    end

    test "the tabs carry their counts and the current one is selected", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers")

      assert has_element?(view, "#containers-tabs[role=tablist]")
      assert has_element?(view, "#containers-tab-unmanaged[aria-selected=true]")
      assert has_element?(view, "#containers-tab-managed[aria-selected=false]")
      assert text(view, "#containers-tab-unmanaged") == "Unmanaged 4"
      assert text(view, "#containers-tab-managed") == "Managed 1"
      assert text(view, "#containers-tab-system") == "This app 1"
      assert text(view, "#containers-tab-all") == "All 6"
    end

    test "unmanaged rows show status, reason, image and mounts", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers")
      html = render(view)

      for id <- ~w(aaa111 bbb222 ccc333 ddd444),
          do: assert(has_element?(view, "#container-#{id}"))

      refute has_element?(view, "#container-mmm555")
      refute has_element?(view, "#container-sss666")

      assert has_element?(view, "#container-aaa111 .hl-item-status[aria-label=Running]")
      assert has_element?(view, "#container-bbb222 .hl-item-status[aria-label=Exited]")

      assert has_element?(
               view,
               "#container-ccc333 .hl-item-status.hl-ink-info[aria-label=Created]"
             )

      assert has_element?(
               view,
               "#container-ddd444 .hl-item-status.hl-ink-warning[aria-label=Paused]"
             )

      assert has_element?(view, "#container-aaa111 .hl-tag.hl-info", "importable")
      refute has_element?(view, "#container-aaa111 .hl-item-sub")

      assert text(view, "#container-bbb222 .hl-item-sub") ==
               "No folder mounts at all — named volumes only"

      assert text(view, "#container-ccc333 .hl-item-sub") == "No folder mount under /srv/homelab"
      assert text(view, "#container-aaa111 .hl-mono") == "adguard/adguardhome:v0.107.59"
      assert text(view, "#container-aaa111 .hl-item-meta") == "1 mount"
      assert text(view, "#container-ddd444 .hl-item-meta") == "0 mounts"
      assert_no_daisy(html)
    end

    test "offers the import of what is in scope", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers")

      assert has_element?(view, "#containers-import.hl-notice.hl-info")
      assert text(view, "#containers-import strong") == "1 of these can be imported now"

      assert has_element?(
               view,
               ~s(#containers-review-import[href="/settings?section=import"])
             )
    end

    test "the managed tab marks the rows this app deployed", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers?tab=managed")

      assert has_element?(view, "#containers-tab-managed[aria-selected=true]")
      assert has_element?(view, "#container-mmm555 .hl-tag.hl-primary", "managed")
      refute has_element?(view, "#container-mmm555 .hl-item-sub")
      refute has_element?(view, "#container-aaa111")
      refute has_element?(view, "#containers-import")
      assert_no_daisy(render(view))
    end

    test "the This app tab marks the plane's own containers with their role", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers?tab=system")

      assert has_element?(view, ~s(#container-sss666 .hl-tag[data-system-role="reverse-proxy"]))
      assert has_element?(view, "#container-sss666 [data-system-role] svg.hl-mark")
      refute has_element?(view, "#container-sss666 .hl-tag.hl-primary")
      refute has_element?(view, "#containers-import")
      assert_no_daisy(render(view))
    end

    test "the All tab lists every container", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers?tab=all")

      for id <- ~w(aaa111 bbb222 ccc333 ddd444 mmm555 sss666),
          do: assert(has_element?(view, "#container-#{id}"))

      assert_no_daisy(render(view))
    end

    test "clicking a tab patches the URL and swaps the rows", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers")

      view |> element("#containers-tab-managed") |> render_click()

      assert_patch(view, ~p"/containers?tab=managed")
      assert has_element?(view, "#containers-tab-managed[aria-selected=true]")
      assert has_element?(view, "#container-mmm555")
      refute has_element?(view, "#container-aaa111")
    end
  end

  describe "a container's details" do
    test "open and close from the row's toggle", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers")

      assert has_element?(view, "#container-ccc333-toggle[aria-expanded=false]")
      refute has_element?(view, "#container-ccc333-details")

      view |> element("#container-ccc333-toggle") |> render_click()

      assert has_element?(view, "#container-ccc333-toggle[aria-expanded=true]")
      assert has_element?(view, "#container-ccc333-facts", "Container ID")
      assert has_element?(view, "#container-ccc333-facts", "unless-stopped")
      assert has_element?(view, "#container-ccc333-mounts tr", "/mnt/nas/www")
      assert has_element?(view, "#container-ccc333-mounts tr", "/usr/share/nginx/html")
      assert has_element?(view, "#container-ccc333-mounts tr", "Read-only")
      assert_no_daisy(render(view))

      view |> element("#container-ccc333-toggle") |> render_click()

      refute has_element?(view, "#container-ccc333-details")
    end

    test "say so when a container has no mounts", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers")
      view |> element("#container-ddd444-toggle") |> render_click()

      assert has_element?(view, "#container-ddd444-no-mounts")
      refute has_element?(view, "#container-ddd444-mounts")
    end
  end

  describe "rescan" do
    test "reads the daemon again and closes an open row", %{conn: conn} do
      mixed_daemon()

      {:ok, view, _html} = live(conn, ~p"/containers")
      view |> element("#container-aaa111-toggle") |> render_click()

      stub_daemon([[id: "zzz999", name: "newcomer", mounts: [named_volume("n", "/data")]]])
      view |> element("#containers-rescan") |> render_click()

      assert has_element?(view, "#container-zzz999")
      refute has_element?(view, "#container-aaa111")
      refute has_element?(view, "#container-aaa111-details")
      assert text(view, "#containers-total") == "1 container"
    end
  end

  describe "empty tabs" do
    test "each tab says what it is missing", %{conn: conn} do
      stub_daemon([])

      for tab <- ~w(unmanaged managed system all) do
        {:ok, view, _html} = live(conn, ~p"/containers?tab=#{tab}")

        assert has_element?(view, "#containers-empty.hl-empty")
        refute has_element?(view, "#containers-list")
        assert text(view, "#containers-total") == "0 containers"
        assert_no_daisy(render(view))
      end
    end

    test "an unmanaged tab with nothing on it shows no import offer", %{conn: conn} do
      stub_daemon([[id: "sss666", name: "homelab-traefik", labels: @system]])

      {:ok, view, _html} = live(conn, ~p"/containers")

      assert has_element?(view, "#containers-empty")
      refute has_element?(view, "#containers-import")
    end
  end

  describe "a daemon that will not answer" do
    test "shows an error notice in place of the list and counts", %{conn: conn} do
      Application.put_env(:homelab, :docker_client, Homelab.Docker.UnavailableClient)

      {:ok, view, _html} = live(conn, ~p"/containers")

      assert has_element?(view, "#containers-error.hl-notice.hl-error[role=alert]")
      assert has_element?(view, "#containers-error", "Could not read the daemon")
      refute has_element?(view, "#containers-list")
      refute has_element?(view, "#containers-empty")
      refute has_element?(view, "#containers-total")
      assert text(view, "#containers-tab-unmanaged") == "Unmanaged"
      refute has_element?(view, "#containers-loading")
      assert has_element?(view, "#containers-rescan")
      assert_no_daisy(render(view))
    end
  end
end
