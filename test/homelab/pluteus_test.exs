defmodule Homelab.PluteusTest do
  @moduledoc """
  Installing Pluteus against a mocked daemon. Nothing is deployed here: the release is
  planned and enqueued (`Homelab.Pluteus.InstallReleaseTest` runs it).
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Backups, Deployments, Pluteus, Tenants}
  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments.{Deployment, DeploymentSecret, Release, Releases, SpecBuilder}
  alias Homelab.Mocks.{DockerClient, Orchestrator}
  alias Homelab.Pluteus.Roles

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    volumes([])

    stub(DockerClient, :get, fn
      "/info", _ -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      "/networks/" <> _, _ -> {:ok, %{"Driver" => "bridge"}}
      path, _ -> {:error, {:not_found, path}}
    end)

    :ok
  end

  defp volumes(names),
    do: stub(Orchestrator, :list_volumes, fn -> {:ok, Enum.map(names, &%{name: &1})} end)

  @opts %{
    space: %{name: "Media", slug: "media"},
    domain: "media.example.test",
    oidc_issuer: "https://login.example.test",
    oidc_client_id: "pluteus",
    oidc_client_secret: "from-the-provider",
    folders: [
      %{name: "music", host_path: "/srv/music", days: 180},
      %{name: "films", host_path: "/srv/films", days: 30}
    ]
  }

  defp install(opts \\ %{}), do: @opts |> Map.merge(opts) |> Pluteus.install()

  # The installed apps by role, and the release.
  defp install!(opts \\ %{}) do
    assert {:ok, %{release: release, space: space}} = install(opts)
    {apps(space), release}
  end

  defp apps(space) do
    for d <- Deployments.list_deployments(),
        d.tenant_id == space.id,
        into: %{},
        do: {String.to_existing_atom(d.app_template.source_id), d}
  end

  defp spec(deployment) do
    deployment = Deployments.get_deployment!(deployment.id)
    assert {:ok, spec} = SpecBuilder.build(deployment, acme_ready?: false)
    spec
  end

  defp nothing_left do
    assert Repo.all(Deployment) == []
    assert Repo.all(DeploymentSecret) == []
    assert Repo.all(Release) == []
  end

  test "deploys the four apps in one release, databases first" do
    {apps, release} = install!()
    assert Map.keys(apps) |> Enum.sort() == Enum.sort(Roles.all())
    assert release.deployment_id == apps.app.id

    created =
      for %{type: type} = step when type in [:dependency_container, :app_container] <-
            Enum.sort_by(release.steps, & &1.position),
          do: to_string(step.resource_handle["deployment_id"] || release.deployment_id)

    assert created == Enum.map(Roles.all(), &to_string(apps[&1].id))
  end

  test "only the app has an address, and no app has a host port or HIAB's sign-in" do
    {apps, _} = install!()

    for {role, app} <- apps do
      spec = spec(app)
      assert {role, spec.ports} == {role, []}
      assert {role, app.app_template.auth_integration} == {role, false}
      assert spec.network == "homelab_tenant_media"
      assert app.restart_policy_override == "unless-stopped"
      assert app.domain == if(role == :app, do: "media.example.test")

      assert app.app_template.exposure_mode == if(role == :app, do: :public, else: :service)
    end
  end

  test "each app gets the environment Pluteus documents" do
    {apps, _} = install!()

    %{"POSTGRES_PASSWORD" => db} = spec(apps.db).env
    %{"POSTGRES_PASSWORD" => work_db} = spec(apps.work_db).env
    assert db =~ ~r/\A[0-9a-f]{48}\z/ and work_db =~ ~r/\A[0-9a-f]{48}\z/ and db != work_db

    assert spec(apps.sidecar).env["ALLOWED_ROOTS"] ==
             "/data/storage:/library/music:/library/films"

    env = spec(apps.app).env

    assert %{
             "PHX_HOST" => "media.example.test",
             "SIDECAR_URL" => "http://homelab_media_pluteus-sidecar:8000",
             "OIDC_ISSUER" => "https://login.example.test",
             "OIDC_CLIENT_ID" => "pluteus",
             "OIDC_CLIENT_SECRET" => "from-the-provider",
             "LIBRARY_ROOTS" => "music:/library/music:180;films:/library/films:30"
           } = env

    assert env["DATABASE_URL"] == "ecto://postgres:#{db}@homelab_media_pluteus-db/pluteus"

    assert env["JOBS_DATABASE_URL"] ==
             "ecto://postgres:#{work_db}@homelab_media_pluteus-work-db/pluteus_jobs"

    assert env["CORPUS_DATABASE_URL"] ==
             "ecto://postgres:#{work_db}@homelab_media_pluteus-work-db/pluteus_corpora"

    assert env["SECRET_KEY_BASE"] =~ ~r/\A[0-9a-f]{96}\z/
    assert byte_size(Base.decode64!(env["APP_PASSWORD_KEY"])) == 32
  end

  test "without folders there is no LIBRARY_ROOTS" do
    {apps, _} = install!(%{folders: []})
    refute Map.has_key?(spec(apps.app).env, "LIBRARY_ROOTS")
    assert spec(apps.sidecar).env["ALLOWED_ROOTS"] == "/data/storage"
  end

  test "the secrets are stored encrypted and nowhere else" do
    {apps, _} = install!()
    values = for {_, app} <- apps, {_, v} <- Releases.decrypted_secrets(app.id), do: v
    assert length(values) == 8

    stored =
      inspect([Repo.all(Deployment), Repo.all(AppTemplate), Repo.all(DeploymentSecret)],
        limit: :infinity,
        printable_limit: :infinity
      )

    for value <- values, do: refute(stored =~ value)
  end

  test "a secret that is replaced is what the next deploy gives the app" do
    {apps, _} = install!()
    assert {:ok, _} = Releases.put_secret(apps.app.id, "OIDC_CLIENT_SECRET", "rotated")
    assert spec(apps.app).env["OIDC_CLIENT_SECRET"] == "rotated"
  end

  test "the sidecar reads the app's storage, and both read the folders, without writing" do
    {apps, _} = install!()
    mounts = fn app -> Map.new(SpecBuilder.volumes(app), &{&1.target, &1}) end
    {app, sidecar} = {mounts.(apps.app), mounts.(apps.sidecar)}

    assert app["/data/storage"].source == sidecar["/data/storage"].source
    refute app["/data/storage"][:read_only]
    assert sidecar["/data/storage"].read_only

    for role <- [app, sidecar],
        {name, path} <- [{"music", "/srv/music"}, {"films", "/srv/films"}] do
      assert %{type: "bind", source: ^path, read_only: true} = role["/library/#{name}"]
    end
  end

  test "what can be downloaded again and the operator's folders are left out of backups" do
    {apps, _} = install!()

    kept = fn app ->
      for %{state: :unprotected, path: path} <- Backups.mount_coverage(app), do: path
    end

    assert kept.(apps.db) == ["/var/lib/postgresql/data"]
    assert kept.(apps.work_db) == []
    assert kept.(apps.sidecar) == []
    assert Enum.sort(kept.(apps.app)) == ["/data/inbox", "/data/storage"]
  end

  test "is refused in a space that has it, and goes into another with secrets of its own" do
    {first, _} = install!()

    assert install(%{space: first.app.tenant_id, domain: "b.example.test"}) ==
             {:error, :pluteus_in_space}

    other = insert(:tenant, slug: "other")
    {second, _} = install!(%{space: other.id, domain: "b.example.test"})

    assert second.app.app_template_id == first.app.app_template_id
    refute Releases.decrypted_secrets(second.db.id) == Releases.decrypted_secrets(first.db.id)
    assert Enum.sort(Enum.map(Pluteus.spaces(), & &1.slug)) == ["media", "other"]
  end

  test "is refused over the volumes of an earlier one, and leaves nothing" do
    volumes(["homelab-media-pluteus-db-var-lib-postgresql-data", "unrelated"])

    assert install() ==
             {:error, {:volumes_exist, ["homelab-media-pluteus-db-var-lib-postgresql-data"]}}

    nothing_left()
    assert Tenants.get_tenant_by_slug("media") == {:error, :not_found}
  end

  test "leaves nothing when Docker does not answer, and keeps a space that was there" do
    stub(Orchestrator, :list_volumes, fn -> {:error, {:connection_error, :econnrefused}} end)
    tenant = insert(:tenant)

    assert install(%{space: tenant.id}) == {:error, {:connection_error, :econnrefused}}
    nothing_left()
    assert {:ok, _} = Tenants.get_tenant(tenant.id)
  end
end
