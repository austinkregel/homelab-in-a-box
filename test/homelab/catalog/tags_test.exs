defmodule Homelab.Catalog.TagsTest do
  @moduledoc """
  Which versions the picker offers, and in what order. The registry itself is a
  `Homelab.FakeRegistry`; how Distribution talks to it is covered in its own tests.
  """
  # Not async: these point the configured registry client at the real Distribution.
  use ExUnit.Case, async: false

  alias Homelab.Catalog.{ImageTag, Tags}
  alias Homelab.FakeRegistry
  alias Homelab.Registries.Distribution

  setup do
    previous = Application.get_env(:homelab, :registry_client)
    Application.put_env(:homelab, :registry_client, Distribution)
    on_exit(fn -> Application.put_env(:homelab, :registry_client, previous) end)
    :ok
  end

  defp registry(tags, opts \\ []) do
    FakeRegistry.start(%{"team/app" => %{tags: tags}}, opts)
  end

  defp names({:ok, tags}), do: Enum.map(tags, & &1.tag)

  describe "available_for/2 — order" do
    test "the deployed variant first by version, then other variants, then unversioned" do
      registry =
        registry([
          "1.24",
          "latest",
          "1.25-alpine",
          "1.25",
          "sha-798f815",
          "1.24-alpine",
          "1.25.1",
          "bookworm"
        ])

      assert names(Tags.available_for("#{registry.host}/team/app:1.24")) == [
               "1.25.1",
               "1.25",
               "1.24",
               "1.25-alpine",
               "1.24-alpine",
               "bookworm",
               "latest",
               "sha-798f815"
             ]
    end

    test "a deployment on a variant sees that variant first" do
      registry = registry(["1.25", "1.24-alpine", "1.25-alpine", "1.24"])

      assert names(Tags.available_for("#{registry.host}/team/app:1.24-alpine")) == [
               "1.25-alpine",
               "1.24-alpine",
               "1.25",
               "1.24"
             ]
    end

    test "a deployment on an unversioned tag prefers no variant" do
      # Nothing in `latest` says which variant it is, so versions alone decide.
      registry = registry(["1.0", "2.0-alpine", "latest"])

      assert names(Tags.available_for("#{registry.host}/team/app")) == [
               "2.0-alpine",
               "1.0",
               "latest"
             ]
    end

    test "tags equal in version and precision are alphabetical" do
      registry = registry(["1.0-slim", "1.0-alpine", "1.0"])

      assert names(Tags.available_for("#{registry.host}/team/app:1.0-slim")) == [
               "1.0-slim",
               "1.0",
               "1.0-alpine"
             ]
    end

    test "tags naming the same version keep the more specific one first" do
      registry = registry(["8.3", "8", "8.3.0"])

      assert names(Tags.available_for("#{registry.host}/team/app:8.3")) == ["8.3.0", "8.3", "8"]
    end

    test "versions compare as versions, not as strings" do
      registry = registry(["1.9.0", "1.10.0", "v1.11.0"])

      assert names(Tags.available_for("#{registry.host}/team/app:1.9.0")) ==
               ["v1.11.0", "1.10.0", "1.9.0"]
    end

    test "linuxserver.io builds of one version are one stream, newest build first" do
      registry =
        registry([
          "4.0.14.2939-ls299",
          "4.0.16.2944-ls300",
          "4.0.14.2939-ls300",
          "4.0.16.2944-ls301",
          "5.14-2.0.0.5344-ls10"
        ])

      assert names(Tags.available_for("#{registry.host}/team/app:4.0.14.2939-ls300")) == [
               "4.0.16.2944-ls301",
               "4.0.16.2944-ls300",
               "4.0.14.2939-ls300",
               "4.0.14.2939-ls299",
               "5.14-2.0.0.5344-ls10"
             ]
    end

    test "every page of the registry's list is considered" do
      # The fake serves two tags a page; the newest is on the last one.
      registry = registry(["1.0", "1.1", "1.2", "1.3", "1.4"])

      assert {:ok, [%ImageTag{tag: "1.4"} | _]} =
               Tags.available_for("#{registry.host}/team/app:1.0")
    end

    test "honours a limit" do
      registry = registry(["1.0", "1.1", "1.2"])

      assert names(Tags.available_for("#{registry.host}/team/app:1.0", limit: 1)) == ["1.2"]
    end
  end

  describe "available_for/2 — prereleases" do
    setup do
      %{registry: registry(["16.4", "17.0-rc1", "17.0-beta2", "17.0", "18.0-rc1", "latest"])}
    end

    test "a deployment on a stable release is not offered prereleases", %{registry: registry} do
      assert names(Tags.available_for("#{registry.host}/team/app:16.4")) ==
               ["17.0", "16.4", "latest"]
    end

    test "a deployment already on a prerelease is", %{registry: registry} do
      assert names(Tags.available_for("#{registry.host}/team/app:17.0-rc1")) ==
               ["18.0-rc1", "17.0", "17.0-rc1", "17.0-beta2", "16.4", "latest"]
    end

    test "asking explicitly overrides the default either way", %{registry: registry} do
      assert "18.0-rc1" in names(
               Tags.available_for("#{registry.host}/team/app:16.4", prereleases: true)
             )

      refute "18.0-rc1" in names(
               Tags.available_for("#{registry.host}/team/app:17.0-rc1", prereleases: false)
             )
    end

    test "prereleases_by_default?/1 follows the deployed tag" do
      refute Tags.prereleases_by_default?("nginx:1.25")
      refute Tags.prereleases_by_default?("nginx")
      assert Tags.prereleases_by_default?("nginx:1.27.0-rc1-alpine")
    end
  end

  describe "available_for/2 — nothing to ask" do
    test "a digest-pinned ref has no tag to move, and no request is made" do
      registry = registry(["1.0"])

      assert {:error, :unsupported} =
               Tags.available_for("#{registry.host}/team/app@sha256:abc123")

      refute_received {:registry_request, _, _, _, _}
    end

    test "a malformed ref is unsupported rather than an exception" do
      assert {:error, :unsupported} = Tags.available_for("")
    end
  end

  describe "available_for/2 — a registry that does not answer" do
    test "an unknown repository is :not_found, not an empty picker" do
      registry = registry(["1.0"])

      assert {:error, :not_found} = Tags.available_for("#{registry.host}/team/other:1.0")
    end

    test "a refused token is an error, not an empty picker" do
      registry = registry(["1.0"], token_status: 401)

      assert {:error, {:token_failed, _}} = Tags.available_for("#{registry.host}/team/app:1.0")
    end

    test "an unreachable registry is :unreachable" do
      registry = registry(["1.0"])
      Bypass.down(registry.bypass)

      assert {:error, {:unreachable, _}} = Tags.available_for("#{registry.host}/team/app:1.0")
    end
  end

  describe "supported?/1" do
    test "any parseable, tag-addressed ref, on any registry" do
      assert Tags.supported?("nginx:1.24")
      assert Tags.supported?("ghcr.io/hotio/sonarr:release")
      assert Tags.supported?("registry.example.com:5000/app")
      refute Tags.supported?("nginx@sha256:abc123")
      refute Tags.supported?("")
      refute Tags.supported?(nil)
    end
  end
end
