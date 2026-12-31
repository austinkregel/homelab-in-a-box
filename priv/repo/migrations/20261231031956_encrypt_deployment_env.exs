defmodule Homelab.Repo.Migrations.EncryptDeploymentEnv do
  @moduledoc """
  Moves every environment value a deployment stores into `deployment_env`, encrypted.

  Three places had them: `deployment_secrets`, encrypted, which took precedence;
  `deployments.env_overrides`, readable; and the `default_env` of a template made from a
  compose file, readable, which every deployment of the template shared. The environment
  each container is built with stays the same, and that is checked before this commits.

  Everything is read and checked first. A value that cannot be moved stops the migration
  with nothing changed.
  """
  use Ecto.Migration

  alias Homelab.Catalog.EnvSchema
  alias Homelab.Crypto
  alias Homelab.Crypto.KeyCheck
  alias Homelab.SecretKeys

  require Logger

  def up do
    KeyCheck.verify!()

    query!("LOCK TABLE deployments, deployment_secrets, app_templates IN ACCESS EXCLUSIVE MODE")

    templates = templates()
    deployments = deployments(templates, secrets())
    refuse_unreadable!(deployments)

    prepare_table!()
    Enum.each(deployments, &move!/1)
    empty_compose_templates!(templates, deployments)
    query!("ALTER TABLE deployments DROP COLUMN env_overrides")
    forget_step_values!()

    verify!(deployments)
  end

  def down do
    raise Ecto.MigrationError,
      message:
        "Encrypting the environment values cannot be undone. Restore the backup of " <>
          "HIAB's database that was made before the upgrade."
  end

  # --- Reading --------------------------------------------------------------

  defp templates do
    rows("SELECT id, name, source, default_env, required_env, env_schema FROM app_templates")
    |> Map.new(fn [id, name, source, default_env, required_env, env_schema] ->
      {id,
       %{
         id: id,
         name: name,
         compose?: source == "compose",
         default_env: default_env || %{},
         required_env: required_env || [],
         env_schema: env_schema || %{}
       }}
    end)
  end

  defp secrets do
    rows("SELECT deployment_id, key, value FROM deployment_secrets ORDER BY id")
    |> Enum.group_by(&hd/1, fn [_id, key, value] -> {key, value} end)
  end

  # Each deployment with its values as `{key, value}`: the ones in `secrets` are encrypted,
  # and stay as they are.
  defp deployments(templates, secrets) do
    for [id, template_id, overrides] <-
          rows("SELECT id, app_template_id, env_overrides FROM deployments ORDER BY id") do
      template = Map.fetch!(templates, template_id)
      name = "#{template.name} (deployment #{id})"
      secrets = Map.get(secrets, id, [])
      taken = MapSet.new(secrets, &elem(&1, 0))

      operator = texts!(overrides || %{}, taken, name)
      taken = MapSet.union(taken, MapSet.new(operator, &elem(&1, 0)))
      compose = if template.compose?, do: texts!(template.default_env, taken, name), else: []

      %{
        id: id,
        name: name,
        template: template,
        secrets: secrets,
        operator: operator,
        compose: compose
      }
    end
  end

  # As the container was given them. A value whose variable is in `taken` never reached it.
  defp texts!(env, taken, name) do
    for {key, value} <- Enum.sort(env), key not in taken do
      unless is_nil(value) or is_binary(value) or is_number(value) or is_boolean(value) do
        raise "#{key} of #{name} is not a text, so it cannot be a variable. " <>
                "Nothing was changed. Correct it in the version of HIAB that wrote it, " <>
                "then upgrade again."
      end

      {key, to_string(value)}
    end
  end

  defp refuse_unreadable!(deployments) do
    unreadable =
      for %{name: name, id: id, secrets: secrets} <- deployments,
          {key, value} <- secrets,
          Crypto.read(value) == :error,
          do: {name, id, key}

    if unreadable != [] do
      raise """
      These values were encrypted with another key than the one in use:

      #{Enum.map_join(unreadable, "\n", fn {name, _id, key} -> "  #{key} of #{name}" end)}

      Nothing was changed. If you have the key they were encrypted with, this encrypts them \
      with the one in use:

          docker compose -f docker-compose.prod.yml run --rm homelab \\
            eval 'Homelab.Crypto.Rekey.run("<old secret_key_base>")'

      If you do not, they are lost, and their apps have been running without them. These \
      statements in HIAB's database remove them, and new values can be entered after the \
      upgrade:

      #{Enum.map_join(unreadable, "\n", fn {_name, id, key} -> delete_sql(id, key) end)}
      """
    end
  end

  defp delete_sql(id, key) do
    "  DELETE FROM deployment_secrets WHERE deployment_id = #{id} AND key = " <>
      "'#{String.replace(key, "'", "''")}';"
  end

  # --- Writing --------------------------------------------------------------

  defp prepare_table! do
    for sql <- [
          "ALTER TABLE deployment_secrets RENAME TO deployment_env",
          "ALTER SEQUENCE deployment_secrets_id_seq RENAME TO deployment_env_id_seq",
          "ALTER INDEX deployment_secrets_pkey RENAME TO deployment_env_pkey",
          "ALTER INDEX deployment_secrets_deployment_id_key_index " <>
            "RENAME TO deployment_env_deployment_id_key_index",
          "ALTER TABLE deployment_env RENAME CONSTRAINT deployment_secrets_deployment_id_fkey " <>
            "TO deployment_env_deployment_id_fkey",
          "ALTER TABLE deployment_env ALTER COLUMN key TYPE text",
          # What is in the table was generated by HIAB or taken over from a container.
          "ALTER TABLE deployment_env ADD COLUMN origin text NOT NULL DEFAULT 'platform'",
          "ALTER TABLE deployment_env ALTER COLUMN origin DROP DEFAULT",
          "ALTER TABLE deployment_env ADD COLUMN secret boolean NOT NULL DEFAULT true"
        ],
        do: query!(sql)
  end

  defp move!(deployment) do
    for {origin, values} <- [{"operator", deployment.operator}, {"compose", deployment.compose}],
        {key, value} <- values do
      query!(
        """
        INSERT INTO deployment_env
          (deployment_id, key, value, origin, secret, inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $5, now(), now())
        """,
        [deployment.id, key, Crypto.encrypt(value), origin, secret?(deployment.template, key)]
      )
    end

    case names(deployment.operator ++ deployment.compose) do
      "" -> :ok
      names -> Logger.info("Encrypted the variables of #{deployment.name}: #{names}")
    end
  end

  defp secret?(template, key) do
    case EnvSchema.secret(template.env_schema, key) do
      {:ok, declared} -> declared
      :undeclared -> SecretKeys.sensitive?(key)
    end
  end

  # The names stay, as variables a deployment of the template has to have. One that has
  # none has nowhere to move its values to.
  defp empty_compose_templates!(templates, deployments) do
    used = MapSet.new(deployments, & &1.template.id)

    for {id, %{compose?: true, default_env: env} = template} <- templates, env != %{} do
      keys = env |> Map.keys() |> Enum.sort()

      query!("UPDATE app_templates SET default_env = '{}', required_env = $1 WHERE id = $2", [
        Enum.uniq(template.required_env ++ keys),
        id
      ])

      if id not in used do
        Logger.info(
          "Removed the values of #{Enum.join(keys, ", ")} from the compose template " <>
            "#{template.name}, which no deployment uses"
        )
      end
    end
  end

  # What two steps recorded of the environment they read: the databases and the user.
  defp forget_step_values! do
    query!("""
    UPDATE release_steps
    SET resource_handle = resource_handle - 'databases' - 'user' - 'database'
    WHERE type IN ('ensure_databases', 'ensure_datastore_grants')
      AND resource_handle ?| ARRAY['databases', 'user', 'database']
    """)
  end

  # --- Checking -------------------------------------------------------------

  defp verify!(deployments) do
    stored =
      rows("SELECT deployment_id, key, value, origin FROM deployment_env")
      |> Enum.group_by(&hd/1, fn [_id, key, value, origin] -> {key, value, origin} end)

    for deployment <- deployments do
      expected =
        Enum.map(deployment.secrets, fn {key, value} -> {key, read!(value), "platform"} end) ++
          Enum.map(deployment.operator, fn {key, value} -> {key, value, "operator"} end) ++
          Enum.map(deployment.compose, fn {key, value} -> {key, value, "compose"} end)

      moved =
        for {key, value, origin} <- stored[deployment.id] || [],
            do: {key, read!(value), origin}

      if Enum.sort(moved) != Enum.sort(expected) do
        raise "The variables of #{deployment.name} were not stored as they were. " <>
                "Nothing was changed."
      end
    end
  end

  defp read!(value) do
    {:ok, value} = Crypto.read(value)
    value
  end

  defp names(values), do: Enum.map_join(values, ", ", &elem(&1, 0))

  defp rows(sql), do: query!(sql).rows
  defp query!(sql, params \\ []), do: repo().query!(sql, params)
end
