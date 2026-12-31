defmodule Homelab.Deployments.EnvironmentTest do
  use Homelab.DataCase, async: true

  import Homelab.Factory

  alias Homelab.Crypto
  alias Homelab.Deployments
  alias Homelab.Deployments.{Environment, EnvVar, SpecBuilder}

  defp with_template(template, attrs \\ []) do
    :deployment
    |> insert([app_template: insert(:app_template, template)] ++ attrs)
    |> then(&Deployments.get_deployment!(&1.id))
  end

  defp unreadable(key), do: %EnvVar{key: key, value: "from-another-key", origin: :platform}

  defp stored(deployment, key),
    do: Repo.get_by!(EnvVar, deployment_id: deployment.id, key: key)

  defp row(deployment, key) do
    deployment.id
    |> Deployments.get_deployment!()
    |> Environment.rows()
    |> Enum.find(&(&1.key == key))
  end

  describe "what is stored" do
    test "is ciphertext, for a variable that is not secret too, and is not printed" do
      d = with_template(%{})

      :ok =
        Environment.apply(d, [
          {:put, "TOKEN", "hunter2-secret", secret: true},
          {:put, "REGION", "hunter2-plain", secret: false}
        ])

      for key <- ~w(TOKEN REGION) do
        var = stored(d, key)
        refute var.value =~ "hunter2"
        assert {:ok, "hunter2" <> _} = Crypto.read(var.value)
        refute inspect(var) =~ var.value
      end

      assert Environment.values(d) ==
               {:ok, %{"TOKEN" => "hunter2-secret", "REGION" => "hunter2-plain"}}
    end

    test "comes back byte for byte" do
      d = with_template(%{})

      values = %{
        "EMPTY" => "",
        "LINES" => "a\r\nb\n\n",
        "UNICODE" => "🔑 é",
        "LOOKS_ENCRYPTED" => Crypto.encrypt("x")
      }

      {:ok, d} = Deployments.update_deployment(d, %{env: values})
      assert Environment.values(d) == {:ok, values}
    end
  end

  describe "a value the key does not open" do
    test "is an error that names every such variable, wherever values are read" do
      vars = [unreadable("B"), unreadable("A")] ++ env_vars(%{"FINE" => "x"})
      d = with_template(%{default_env: %{"A" => "default"}}, env_vars: vars)

      for read <- [&Environment.values/1, &Environment.layers/1, &Environment.effective/1] do
        assert {:error, {:undecryptable_env, keys}} = read.(d)
        assert Enum.sort(keys) == ["A", "B"]
      end

      assert Enum.sort(Environment.unreadable_keys(d)) == ["A", "B"]
    end

    test "is listed without a value, and is not taken for the template's default" do
      d = with_template(%{default_env: %{"A" => "default"}}, env_vars: [unreadable("A")])
      assert %{readable?: false, value: nil, from: :platform} = row = row(d, "A")
      assert Environment.reveal(d, row) == {:error, {:undecryptable_env, ["A"]}}
    end

    test "can be renamed, removed and replaced without being read" do
      d = with_template(%{}, env_vars: for(k <- ~w(A B C), do: unreadable(k)))

      assert :ok =
               Environment.apply(d, [
                 {:rename, "A", "Z"},
                 {:delete, "B"},
                 {:put, "C", "new", []}
               ])

      assert Environment.values(d) == {:error, {:undecryptable_env, ["Z"]}}
      assert {:ok, "new"} = Crypto.read(stored(d, "C").value)
    end
  end

  describe "rows/1" do
    test "has the template's defaults, and what the deployment says over them" do
      template = %{
        default_env: %{"TZ" => "UTC", "MODE" => "a", "DB_PASSWORD" => "changeme", "RETRIES" => 3}
      }

      vars = env_vars(%{"MODE" => "b", "EXTRA_TOKEN" => "t"})
      rows = with_template(template, env_vars: vars) |> Environment.rows()

      assert Enum.map(rows, & &1.key) == ~w(DB_PASSWORD EXTRA_TOKEN MODE RETRIES TZ)
      rows = Map.new(rows, &{&1.key, &1})

      assert %{from: :catalog, value: "UTC", secret: false, default: nil} = rows["TZ"]
      assert %{from: :catalog, value: "3"} = rows["RETRIES"]
      assert %{from: :operator, value: "b", default: "a", in_catalog?: true} = rows["MODE"]

      assert %{from: :operator, value: nil, secret: true, in_catalog?: false} =
               rows["EXTRA_TOKEN"]

      # A password the catalog suggests is masked, and so is not given as a value.
      assert %{from: :catalog, value: nil, secret: true} = rows["DB_PASSWORD"]
    end

    test "does not give away a default that holds a credential" do
      template = %{default_env: %{"DB_PASSWORD" => "changeme"}}
      vars = env_vars(%{"DB_PASSWORD" => "mine"}, secret: false)

      assert %{default: nil, value: "mine"} =
               with_template(template, env_vars: vars) |> row("DB_PASSWORD")
    end

    test "reveals each on request" do
      d =
        with_template(%{default_env: %{"DB_PASSWORD" => "changeme"}},
          env_vars: env_vars(%{"TOKEN" => "t"})
        )

      assert Environment.reveal(d, row(d, "DB_PASSWORD")) == {:ok, "changeme"}
      assert Environment.reveal(d, row(d, "TOKEN")) == {:ok, "t"}

      gone = row(d, "TOKEN")
      :ok = Environment.apply(d, [{:delete, "TOKEN"}])

      assert Environment.reveal(Deployments.get_deployment!(d.id), gone) ==
               {:error, :not_found}
    end
  end

  describe "apply/2" do
    test "makes a value the operator's, and keeps its mark unless it is said" do
      d = with_template(%{})
      :ok = Environment.put_platform(d.id, "A", "1", secret: false)

      :ok = Environment.apply(d, [{:put, "A", "2", []}])
      assert %{origin: :operator, secret: false} = stored(d, "A")

      :ok = Environment.apply(d, [{:put, "A", "2", secret: true}])
      assert %{secret: true} = stored(d, "A")
    end

    test "marks a new variable secret, unless the template says it is not" do
      schema = %{"PUBLIC" => %{"secret" => false}, "GREETING" => %{"secret" => true}}
      d = with_template(%{env_schema: schema})
      {:ok, d} = Deployments.update_deployment(d, %{env: %{"PUBLIC" => "a", "OTHER" => "b"}})

      assert Environment.secret_keys(d) == MapSet.new(["OTHER"])
    end

    test "a change of the mark alone leaves the value and who set it" do
      d = with_template(%{})
      :ok = Environment.put_platform(d.id, "A", "1")
      before = stored(d, "A")

      :ok = Environment.apply(d, [{:mark, "A", false}])
      assert %{secret: false, origin: :platform, value: value} = stored(d, "A")
      assert value == before.value
    end

    test "two variables can swap their names" do
      d = with_template(%{}, env_vars: env_vars(%{"A" => "1", "B" => "2"}))
      :ok = Environment.apply(d, [{:rename, "A", "B"}, {:rename, "B", "A"}])
      assert env_of(d) == %{"A" => "2", "B" => "1"}
    end

    test "a name can be given to another variable once its own is removed" do
      d = with_template(%{}, env_vars: env_vars(%{"A" => "1", "B" => "2"}))
      :ok = Environment.apply(d, [{:delete, "B"}, {:rename, "A", "B"}])
      assert env_of(d) == %{"B" => "1"}
    end

    test "is all or nothing, and an error has no value in it" do
      d = with_template(%{}, env_vars: env_vars(%{"A" => "1", "B" => "2"}))

      for changes <- [
            [{:put, "A", "sekrit", []}, {:delete, "MISSING"}],
            [{:put, "A", "sekrit", []}, {:mark, "MISSING", true}],
            [{:put, "NEW", "sekrit", []}, {:rename, "A", "B"}],
            [{:put, "A", "sekrit", []}, {:put, "A", "sekrit", []}],
            [{:put, "A", "sekrit", []}, {:delete, "A"}],
            [{:put, "A", "sek\0rit", []}],
            [{:put, "", "sekrit", []}],
            [{:put, "A=B", "sekrit", []}],
            [{:put, "A\nB", "sekrit", []}]
          ] do
        assert {:error, {:invalid_env, message}} = Environment.apply(d, changes)
        refute message =~ "sekrit"
        assert env_of(d) == %{"A" => "1", "B" => "2"}
      end
    end

    test "a refused environment leaves the rest of the deployment as it was too" do
      d = with_template(%{})

      assert {:error, changeset} =
               Deployments.update_deployment(d, %{
                 domain: "new.example.com",
                 env: %{"A" => "1"},
                 env_remove: ["MISSING"]
               })

      assert ["MISSING is not set on this deployment"] = errors_on(changeset).env
      assert Repo.reload!(d).domain == d.domain
      assert env_of(d) == %{}
    end
  end

  describe "a required variable" do
    defp required(attrs \\ %{}) do
      with_template(
        Map.merge(%{default_env: %{}, required_env: ["DEBUG", "TZ"]}, attrs),
        env_vars: env_vars(%{"DEBUG" => "1", "TZ" => "UTC", "MINE" => "x"}, origin: :compose)
      )
    end

    test "cannot be removed or renamed, by the page or the API, and nothing is changed" do
      d = required()
      before = env_of(d)

      for changes <- [[{:delete, "DEBUG"}], [{:rename, "DEBUG", "VERBOSE"}, {:delete, "MINE"}]] do
        assert {:error, {:invalid_env, "DEBUG is required" <> _}} = Environment.apply(d, changes)
        assert env_of(d) == before
      end

      assert {:error, changeset} = Deployments.update_deployment(d, %{"env_remove" => ["TZ"]})
      assert Homelab.ChangesetErrors.to_sentence(changeset) =~ "TZ is required"
    end

    test "can be left blank, and the app is still built" do
      d = required()
      assert :ok = Environment.apply(d, [{:put, "DEBUG", "", []}, {:delete, "MINE"}])

      d = Deployments.get_deployment!(d.id)
      assert {:ok, %{env: %{"DEBUG" => "", "TZ" => "UTC"}}} = SpecBuilder.build(d)
    end

    test "can be removed in the change that ends the reason for it" do
      schema = %{"KEY" => %{"required_when" => %{"MODE" => "a"}}, "MODE" => %{}}

      d =
        with_template(%{default_env: %{}, env_schema: schema},
          env_vars: env_vars(%{"MODE" => "a", "KEY" => "k"})
        )

      assert {:error, {:invalid_env, "KEY is required" <> _}} =
               Environment.apply(d, [{:delete, "KEY"}])

      assert :ok = Environment.apply(d, [{:put, "MODE", "b", []}, {:delete, "KEY"}])
      assert env_of(d) == %{"MODE" => "b"}
    end

    test "is listed as one" do
      d = required()
      assert row(d, "DEBUG").required?
      refute row(d, "MINE").required?
    end
  end

  describe "values HIAB sets" do
    test "are written again, over a compose file's too, and never over the operator's" do
      d =
        with_template(%{},
          env_vars:
            env_vars(%{"COMPOSE" => "c"}, origin: :compose) ++ env_vars(%{"TYPED" => "mine"})
        )

      assert :ok = Environment.put_platform(d.id, "NEW", "1")
      assert :ok = Environment.put_platform(d.id, "NEW", "2")
      assert :ok = Environment.put_platform(d.id, "COMPOSE", "3")

      assert {:error, {:operator_value, "TYPED"}} =
               Environment.put_platform(d.id, "TYPED", "4")

      assert env_of(d) == %{"NEW" => "2", "COMPOSE" => "3", "TYPED" => "mine"}
      assert stored(d, "COMPOSE").origin == :platform
    end

    test "are generated once" do
      d = with_template(%{})

      assert {:ok, first} = Environment.get_or_create(d.id, "PW", fn -> "one" end)
      assert {:ok, ^first} = Environment.get_or_create(d.id, "PW", fn -> flunk("again") end)
      assert %{origin: :platform, secret: true} = stored(d, "PW")
    end

    # A second password would lock the app out of the database that has the first.
    test "are not generated anew over one that cannot be read" do
      d = with_template(%{}, env_vars: [unreadable("PW")])

      assert Environment.get_or_create(d.id, "PW", fn -> flunk("generated") end) ==
               {:error, {:undecryptable_env, ["PW"]}}
    end

    test "are the only ones a release step removes" do
      d = with_template(%{}, env_vars: env_vars(%{"TYPED" => "mine"}))
      :ok = Environment.put_platform(d.id, "OURS", "1")
      :ok = Environment.put_platform(d.id, "KEPT", "1")

      assert {:ok, 1} = Environment.delete_platform(d.id, ["OURS", "TYPED"])
      assert env_of(d) == %{"TYPED" => "mine", "KEPT" => "1"}
    end
  end

  test "a snapshot puts variables back as they were, and removes the ones added since" do
    d = with_template(%{}, env_vars: env_vars(%{"A" => "1", "OTHER" => "o"}))
    before = stored(d, "A")
    snapshot = Environment.snapshot(d.id, ["A", "ADDED"])
    refute inspect(snapshot) =~ ~s("1")

    :ok = Environment.apply(d, [{:put, "A", "2", secret: true}, {:put, "ADDED", "x", []}])
    :ok = Environment.apply(d, [{:put, "OTHER", "changed", []}])

    :ok = Environment.restore(d.id, snapshot)
    assert env_of(d) == %{"A" => "1", "OTHER" => "changed"}
    assert Map.take(stored(d, "A"), [:origin, :secret]) == Map.take(before, [:origin, :secret])
  end

  describe "shared_with/2" do
    setup do
      tenant = insert(:tenant)

      app =
        insert(:deployment,
          tenant: tenant,
          env_vars:
            env_vars(%{"DB_PASSWORD" => "long-shared-password", "DB_USER" => "application"})
        )

      %{tenant: tenant, app: app}
    end

    defp ids(deployments), do: Enum.map(deployments, & &1.id)

    test "finds the database that was given the same password, under any name", ctx do
      db =
        insert(:deployment,
          tenant: ctx.tenant,
          env_vars: env_vars(%{"POSTGRES_PASSWORD" => "long-shared-password"})
        )

      insert(:deployment, tenant: ctx.tenant, env_vars: env_vars(%{"PASSWORD" => "another-one"}))
      insert(:deployment, env_vars: env_vars(%{"PASSWORD" => "long-shared-password"}))

      assert ids(Environment.shared_with(ctx.app, "DB_PASSWORD")) == [db.id]
      assert ids(Environment.shared_with(db, "POSTGRES_PASSWORD")) == [ctx.app.id]
    end

    test "finds it in a connection string, either way round", ctx do
      url = "postgres://application:long-shared-password@db/app"

      worker =
        insert(:deployment, tenant: ctx.tenant, env_vars: env_vars(%{"DATABASE_URL" => url}))

      assert ids(Environment.shared_with(ctx.app, "DB_PASSWORD")) == [worker.id]
      assert ids(Environment.shared_with(worker, "DATABASE_URL")) == [ctx.app.id]
      # The user is in there too, and is no credential.
      assert Environment.shared_with(ctx.app, "DB_USER") == []
    end
  end

  describe "take_changes/1" do
    test "leaves attributes without an environment alone" do
      assert Environment.take_changes(%{"domain" => "a.example.com"}) ==
               {:ok, [], %{"domain" => "a.example.com"}}
    end

    test "refuses the old name whichever way it is written" do
      for attrs <- [%{env_overrides: %{}}, %{"env_overrides" => %{"A" => "sekrit"}}] do
        assert {:error, {:env_overrides, message}} = Environment.take_changes(attrs)
        assert message =~ "env"
        refute message =~ "sekrit"
      end
    end
  end
end
