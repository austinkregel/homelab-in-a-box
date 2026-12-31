defmodule Homelab.Deployments.Environment do
  @moduledoc """
  A deployment's environment variables: the only reader and writer of
  `Homelab.Deployments.EnvVar`, whose values are encrypted.

  A value that the current key does not open is an error that names its variable. It is
  never left out and never blank: an app started without its database password, or with an
  empty one, can take its data for a new install's.

  Errors name variables and never carry a value.
  """

  import Ecto.Query
  import Kernel, except: [apply: 2]

  alias Homelab.Catalog.EnvSchema
  alias Homelab.Crypto
  alias Homelab.Deployments.{Deployment, EnvVar}
  alias Homelab.Repo
  alias Homelab.SecretKeys

  @type key :: String.t()
  @type unreadable :: {:undecryptable_env, [key()]}

  @typedoc """
  A change to one variable, as the operator makes it.

    * `{:put, key, value, opts}` sets it. `secret: boolean` in `opts` marks it; without, a
      variable that is there keeps its mark, and a new one gets `secret_by_default?/2`.
    * `{:rename, from, to}` keeps its value, which is not decrypted for it.
    * `{:mark, key, secret?}` changes only the mark.
    * `{:delete, key}` removes it.
  """
  @type change ::
          {:put, key(), String.t(), keyword()}
          | {:rename, key(), key()}
          | {:mark, key(), boolean()}
          | {:delete, key()}

  @typedoc """
  A variable as a page lists it. `from` is `:catalog` for one that only the template has.
  `value` is nil when it is `secret`, and when it is not `readable?`. `default` is what the
  template says where the deployment says something else; nil when that would show a
  credential. `required?` is whether the app is refused without a value of its own for it.
  """
  @type row :: %{
          key: key(),
          from: :catalog | :operator | :platform | :compose,
          secret: boolean(),
          readable?: boolean(),
          value: String.t() | nil,
          in_catalog?: boolean(),
          required?: boolean(),
          default: String.t() | nil
        }

  # --- Reading ---------------------------------------------------------------

  @doc "The deployment's own variables, decrypted. The template's defaults are not in it."
  @spec values(Deployment.t() | integer()) ::
          {:ok, %{key() => String.t()}} | {:error, unreadable()}
  def values(deployment) do
    with {:ok, read} <- read_all(deployment),
         do: {:ok, Map.new(read, fn {var, value} -> {var.key, value} end)}
  end

  @doc """
  `values/1` in the two layers a container's environment is built from: `compose` goes
  under what HIAB works out for the container, and `set` over it.
  """
  @spec layers(Deployment.t()) ::
          {:ok, %{compose: %{key() => String.t()}, set: %{key() => String.t()}}}
          | {:error, unreadable()}
  def layers(deployment) do
    with {:ok, read} <- read_all(deployment) do
      {compose, set} = Enum.split_with(read, fn {var, _value} -> var.origin == :compose end)
      to_map = &Map.new(&1, fn {var, value} -> {var.key, value} end)
      {:ok, %{compose: to_map.(compose), set: to_map.(set)}}
    end
  end

  @doc "`values/1` over the defaults of the deployment's template, which has to be loaded."
  @spec effective(Deployment.t()) :: {:ok, %{key() => String.t()}} | {:error, unreadable()}
  def effective(%Deployment{} = deployment) do
    with {:ok, values} <- values(deployment), do: {:ok, Map.merge(defaults(deployment), values)}
  end

  @doc "The deployments with their variables looked up at once, to list them all."
  @spec preload([Deployment.t()]) :: [Deployment.t()]
  def preload(deployments), do: Repo.preload(deployments, [:env_vars])

  @doc "Every variable the deployment has a value for, its template's defaults included."
  @spec rows(Deployment.t()) :: [row()]
  def rows(%Deployment{} = deployment) do
    defaults = defaults(deployment)
    stored = Map.new(stored(deployment), &{&1.key, &1})
    required = required_keys(deployment.app_template, readable(stored(deployment)))

    (Map.keys(defaults) ++ Map.keys(stored))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn key ->
      key |> row(stored[key], defaults, deployment) |> Map.put(:required?, key in required)
    end)
  end

  @doc """
  The variables that `template` requires and `own`, the deployment's own values, does not
  have. A default of the template does not count as one.
  """
  @spec missing_required(Homelab.Catalog.AppTemplate.t() | map(), %{key() => String.t()}) ::
          [key()]
  def missing_required(template, own),
    do: template |> required_keys(own) |> Enum.reject(&Map.has_key?(own, &1))

  # Conditions read the effective environment, so a mode that a default of the template
  # carries still pulls in its branch.
  defp required_keys(nil, _own), do: []

  defp required_keys(template, own) do
    effective = Map.merge(template.default_env || %{}, own)

    Enum.uniq(
      (template.required_env || []) ++
        EnvSchema.required_keys(Map.get(template, :env_schema), effective)
    )
  end

  defp readable(vars) do
    for var <- vars, {:ok, value} <- [Crypto.read(var.value)], into: %{}, do: {var.key, value}
  end

  defp row(key, nil, defaults, deployment) do
    secret? = secret_default?(deployment, key)

    %{
      key: key,
      from: :catalog,
      secret: secret?,
      readable?: true,
      value: if(secret?, do: nil, else: to_string(defaults[key])),
      in_catalog?: true,
      default: nil
    }
  end

  defp row(key, %EnvVar{} = var, defaults, deployment) do
    {readable?, value} =
      case Crypto.read(var.value) do
        {:ok, value} -> {true, value}
        :error -> {false, nil}
      end

    in_catalog? = Map.has_key?(defaults, key)

    %{
      key: key,
      from: var.origin,
      secret: var.secret,
      readable?: readable?,
      value: if(var.secret, do: nil, else: value),
      in_catalog?: in_catalog?,
      default:
        if(in_catalog? and not secret_default?(deployment, key), do: to_string(defaults[key]))
    }
  end

  # The template's own values are not encrypted. One that holds a credential, a password the
  # catalog suggests, is still masked.
  defp secret_default?(%Deployment{app_template: template}, key), do: holds_secret?(template, key)

  @doc "The value of a row of `rows/1`, for whoever asked to see it."
  @spec reveal(Deployment.t(), row()) :: {:ok, String.t()} | {:error, :not_found | unreadable()}
  def reveal(%Deployment{} = deployment, %{from: :catalog, key: key}) do
    case defaults(deployment) do
      %{^key => default} -> {:ok, to_string(default)}
      _defaults -> {:error, :not_found}
    end
  end

  def reveal(%Deployment{} = deployment, %{key: key}) do
    case Enum.find(stored(deployment), &(&1.key == key)) do
      nil -> {:error, :not_found}
      var -> with {:ok, {_var, value}} <- read(var), do: {:ok, value}
    end
  end

  # A shorter value is found in others by chance.
  @shared_length 8

  @doc """
  The other apps of the space that were given the credential in `key` too, such as the
  database an app has its password for. A connection string that has it in it counts.
  """
  @spec shared_with(Deployment.t(), key()) :: [Deployment.t()]
  def shared_with(%Deployment{id: id, tenant_id: tenant_id} = deployment, key) do
    case values(deployment) do
      {:ok, %{^key => value}} ->
        from(d in Deployment, where: d.tenant_id == ^tenant_id and d.id != ^id, order_by: d.id)
        |> Repo.all()
        |> Repo.preload([:app_template, :env_vars])
        |> Enum.filter(&holds?(&1, {key, value}))

      _ ->
        []
    end
  end

  defp holds?(deployment, credential) do
    Enum.any?(stored(deployment), fn var ->
      case read(var) do
        {:ok, {%{key: key}, value}} ->
          part_of?(credential, value) or part_of?({key, value}, elem(credential, 1))

        {:error, _unreadable} ->
          false
      end
    end)
  end

  # A user or a database name is in connection strings that share no credential.
  defp part_of?({key, value}, whole) do
    SecretKeys.sensitive?(key) and String.length(value) >= @shared_length and
      String.contains?(whole, value)
  end

  @doc "The deployment's own variables that are marked secret."
  @spec secret_keys(Deployment.t()) :: MapSet.t(key())
  def secret_keys(deployment),
    do: for(%{secret: true, key: key} <- stored(deployment), into: MapSet.new(), do: key)

  @doc "The deployment's own variables whose value the current key does not open."
  @spec unreadable_keys(Deployment.t()) :: [key()]
  def unreadable_keys(deployment) do
    case read_all(deployment) do
      {:ok, _read} -> []
      {:error, {:undecryptable_env, keys}} -> keys
    end
  end

  @doc """
  What to tell the operator about variables that cannot be read.
  """
  @spec describe_unreadable([key()]) :: String.t()
  def describe_unreadable(keys) do
    "These environment variables were encrypted with another key and cannot be read: " <>
      "#{Enum.join(keys, ", ")}. Enter them again on the Environment tab, or put the old " <>
      "secret_key_base back."
  end

  # --- The secret mark ------------------------------------------------------

  @doc """
  Whether a new variable starts out secret: what the template's `env_schema` declares for
  it, and otherwise yes.
  """
  @spec secret_by_default?(map() | nil, key()) :: boolean()
  def secret_by_default?(env_schema, key) do
    case EnvSchema.secret(env_schema, key) do
      {:ok, declared} -> declared
      :undeclared -> true
    end
  end

  @doc """
  Whether a value that nobody marked holds a credential: what the `env_schema` declares, and
  otherwise what the name suggests.
  """
  @spec holds_secret?(map() | nil, key()) :: boolean()
  def holds_secret?(template, key) do
    case EnvSchema.secret(template && template.env_schema, key) do
      {:ok, declared} -> declared
      :undeclared -> SecretKeys.sensitive?(key)
    end
  end

  # --- The operator's changes -----------------------------------------------

  @doc """
  Makes every change, or none of them. What the operator puts or renames becomes theirs
  (`:operator`), whoever set it before.

  `{:error, {:invalid_env, message}}` when a change makes no sense: a name that no
  environment can hold, a variable that is not there, two changes that end at one name, or
  the removal of a variable that the app is refused without.
  """
  @spec apply(Deployment.t(), [change()]) :: :ok | {:error, {:invalid_env, String.t()}}
  def apply(%Deployment{}, []), do: :ok

  def apply(%Deployment{id: id} = deployment, changes) when is_integer(id) do
    template = Repo.preload(deployment, :app_template).app_template

    with :ok <- validate(changes) do
      Repo.transaction(fn ->
        # Serializes two saves of one deployment.
        Repo.one!(from d in Deployment, where: d.id == ^id, select: d.id, lock: "FOR UPDATE")

        by_kind = Enum.group_by(changes, &elem(&1, 0))
        Enum.each(by_kind[:delete] || [], &delete!(id, &1))
        rename!(id, by_kind[:rename] || [])
        Enum.each(by_kind[:put] || [], &put!(id, template.env_schema, &1))
        Enum.each(by_kind[:mark] || [], &mark!(id, &1))
        keep_required!(id, template, changes)
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp keep_required!(id, template, changes) do
    left = stored(id)
    required = required_keys(template, readable(left))
    gone = for change <- changes, elem(change, 0) in [:delete, :rename], do: elem(change, 1)

    case Enum.find(gone, &(&1 in required and not Enum.any?(left, fn v -> v.key == &1 end))) do
      nil ->
        :ok

      key ->
        refuse(
          "#{key} is required: the app cannot be deployed without it. It can be changed or " <>
            "left blank, but not removed or renamed"
        )
    end
  end

  defp delete!(id, {:delete, key}), do: one!(Repo.delete_all(var(id, key)), key)

  # Through names no variable can have, so two variables can swap theirs.
  defp rename!(id, renames) do
    for {:rename, from, _to} <- renames,
        do: one!(Repo.update_all(var(id, from), set: [key: "=" <> from]), from)

    for {:rename, from, to} <- renames do
      if Repo.exists?(var(id, to)), do: refuse("#{to} is there already")

      one!(
        Repo.update_all(var(id, "=" <> from),
          set: [key: to, origin: :operator, updated_at: now()]
        ),
        from
      )
    end
  end

  defp put!(id, env_schema, {:put, key, value, opts}) do
    secret? = Keyword.get(opts, :secret)

    set =
      [value: Crypto.encrypt(value), origin: :operator, updated_at: now()] ++
        if(is_nil(secret?), do: [], else: [secret: secret?])

    new =
      %{deployment_id: id, key: key, inserted_at: now()}
      |> Map.merge(%{secret: secret_by_default?(env_schema, key)})
      |> Map.merge(Map.new(set))

    Repo.insert_all(EnvVar, [new],
      on_conflict: [set: set],
      conflict_target: [:deployment_id, :key]
    )
  end

  defp mark!(id, {:mark, key, secret?}),
    do: one!(Repo.update_all(var(id, key), set: [secret: secret?, updated_at: now()]), key)

  defp var(id, key), do: from(v in EnvVar, where: v.deployment_id == ^id and v.key == ^key)

  defp one!({1, _}, _key), do: :ok
  defp one!({0, _}, key), do: refuse("#{key} is not set on this deployment")

  defp refuse(message), do: Repo.rollback({:invalid_env, message})

  defp validate(changes) do
    put = for {:put, key, _value, _opts} <- changes, do: key
    renamed = for {:rename, _from, to} <- changes, do: to
    deleted = for {:delete, key} <- changes, do: key

    with :ok <- each(changes, &validate_change/1) do
      cond do
        twice = Enum.find(put ++ renamed, &(&1 in ((put ++ renamed) -- [&1]))) ->
          {:error, {:invalid_env, "#{twice} is there twice"}}

        both = Enum.find(put, &(&1 in deleted)) ->
          {:error, {:invalid_env, "#{both} is both set and removed"}}

        true ->
          :ok
      end
    end
  end

  defp validate_change({:put, key, value, _opts}) do
    with :ok <- validate_key(key) do
      if String.contains?(value, <<0>>),
        do: {:error, {:invalid_env, "The value of #{key} has a NUL byte in it"}},
        else: :ok
    end
  end

  defp validate_change({:rename, _from, to}), do: validate_key(to)
  defp validate_change(_change), do: :ok

  defp validate_key(key) do
    cond do
      String.trim(key) == "" ->
        {:error, {:invalid_env, "A variable has no name"}}

      String.contains?(key, ["=", <<0>>, "\n"]) ->
        {:error, {:invalid_env, "#{inspect(key)} cannot be the name of a variable"}}

      true ->
        :ok
    end
  end

  defp each(list, fun) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # --- Changes from attributes ----------------------------------------------

  @doc """
  Takes the environment out of the attributes of a deployment, as changes for `apply/2`.

  `env` is a map of a variable to its value, or to a map of `"value"` and `"secret"`, either
  of which can be left out; `env_remove` is a list of variables. The API sends both with
  string keys. `env_changes`, with an atom key only, is a list of changes as they are.

  Returns `{:error, {field, message}}` for anything else, `env_overrides` included: it is
  what the API called `env` before, and leaving it out silently would deploy an app without
  its settings.
  """
  @spec take_changes(map()) ::
          {:ok, [change()], map()} | {:error, {:env | :env_remove | :env_overrides, String.t()}}
  def take_changes(attrs) when is_map(attrs) do
    {env, attrs} = pop(attrs, :env)
    {remove, attrs} = pop(attrs, :env_remove)
    {changes, attrs} = Map.pop(attrs, :env_changes, [])

    with :ok <- refuse_overrides(attrs),
         {:ok, puts} <- changes_from_env(env),
         {:ok, deletes} <- changes_from_remove(remove) do
      {:ok, changes ++ puts ++ deletes, attrs}
    end
  end

  defp pop(attrs, field) do
    case Map.pop(attrs, field) do
      {nil, attrs} -> Map.pop(attrs, to_string(field))
      popped -> popped
    end
  end

  defp refuse_overrides(attrs) do
    if Map.has_key?(attrs, :env_overrides) or Map.has_key?(attrs, "env_overrides") do
      {:error,
       {:env_overrides,
        "is not accepted: send the variables to set as env, and the ones to remove as env_remove"}}
    else
      :ok
    end
  end

  defp changes_from_env(nil), do: {:ok, []}

  defp changes_from_env(env) when is_map(env) do
    env
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {key, given}, {:ok, changes} ->
      case change_from(to_string(key), given) do
        {:ok, change} -> {:cont, {:ok, [change | changes]}}
        :error -> {:halt, {:error, {:env, "has something other than a value for #{key}"}}}
      end
    end)
  end

  defp changes_from_env(_env),
    do: {:error, {:env, "must be a map of variables to their values"}}

  defp change_from(key, %{} = given) do
    with {:ok, secret} <- mark_from(given["secret"]),
         [] <- Map.keys(given) -- ~w(value secret) do
      case {Map.fetch(given, "value"), secret} do
        {{:ok, value}, secret} -> put_from(key, value, secret)
        {:error, [secret: secret?]} -> {:ok, {:mark, key, secret?}}
        {:error, []} -> :error
      end
    else
      _ -> :error
    end
  end

  defp change_from(key, value), do: put_from(key, value, [])

  defp mark_from(nil), do: {:ok, []}
  defp mark_from(secret?) when is_boolean(secret?), do: {:ok, [secret: secret?]}
  defp mark_from(_secret), do: :error

  # A number or a boolean in JSON is written as an environment holds it, which is text.
  defp put_from(key, value, opts) when is_binary(value), do: {:ok, {:put, key, value, opts}}

  defp put_from(key, value, opts) when is_number(value) or is_boolean(value),
    do: {:ok, {:put, key, to_string(value), opts}}

  defp put_from(_key, _value, _opts), do: :error

  defp changes_from_remove(nil), do: {:ok, []}

  defp changes_from_remove(keys) when is_list(keys) do
    if Enum.all?(keys, &is_binary/1),
      do: {:ok, Enum.map(keys, &{:delete, &1})},
      else: {:error, {:env_remove, "must be a list of variables"}}
  end

  defp changes_from_remove(_keys), do: {:error, {:env_remove, "must be a list of variables"}}

  # --- HIAB's own values ----------------------------------------------------

  @doc """
  Sets a variable for HIAB. The operator's own value is never overwritten: a release step
  that runs again must not undo an edit made since.

  `secret: false` in `opts` makes a new one readable.
  """
  @spec put_platform(integer(), key(), String.t(), keyword()) ::
          :ok | {:error, {:operator_value, key()}}
  def put_platform(deployment_id, key, plaintext, opts \\ []) do
    encrypted = Crypto.encrypt(plaintext)
    now = now()

    new = %{
      deployment_id: deployment_id,
      key: key,
      value: encrypted,
      origin: :platform,
      secret: Keyword.get(opts, :secret, true),
      inserted_at: now,
      updated_at: now
    }

    not_the_operators =
      from v in EnvVar,
        where: v.origin != :operator,
        update: [set: [value: ^encrypted, origin: :platform, updated_at: ^now]]

    case Repo.insert_all(EnvVar, [new],
           on_conflict: not_the_operators,
           conflict_target: [:deployment_id, :key]
         ) do
      {1, _} -> :ok
      {0, _} -> {:error, {:operator_value, key}}
    end
  end

  @doc """
  The value of a variable, whoever set it, made with `generator` and set for HIAB when there
  is none. A release that is retried gets the value it made the first time.
  """
  @spec get_or_create(integer(), key(), (-> String.t())) ::
          {:ok, String.t()} | {:error, unreadable()}
  def get_or_create(deployment_id, key, generator) when is_function(generator, 0) do
    if not Repo.exists?(var(deployment_id, key)) do
      now = now()

      # Another process can have made one since; the first one stays.
      Repo.insert_all(
        EnvVar,
        [
          %{
            deployment_id: deployment_id,
            key: key,
            value: Crypto.encrypt(generator.()),
            origin: :platform,
            secret: true,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: :nothing,
        conflict_target: [:deployment_id, :key]
      )
    end

    with {:ok, {_var, value}} <- deployment_id |> var(key) |> Repo.one!() |> read(),
         do: {:ok, value}
  end

  @doc "Removes the variables among `keys` that HIAB set. Returns how many."
  @spec delete_platform(integer(), [key()]) :: {:ok, non_neg_integer()}
  def delete_platform(deployment_id, keys) when is_list(keys) do
    {count, _} =
      Repo.delete_all(
        from v in EnvVar,
          where: v.deployment_id == ^deployment_id and v.key in ^keys and v.origin == :platform
      )

    {:ok, count}
  end

  @doc "The variables among `keys` as they are stored, still encrypted, for `restore/2`."
  @spec snapshot(integer(), [key()]) :: %{key() => map() | nil}
  def snapshot(deployment_id, keys) do
    stored =
      from(v in EnvVar, where: v.deployment_id == ^deployment_id and v.key in ^keys)
      |> Repo.all()
      |> Map.new(&{&1.key, Map.take(&1, EnvVar.__schema__(:fields))})

    Map.new(keys, &{&1, stored[&1]})
  end

  @doc "Puts the variables of a `snapshot/2` back, inside the caller's transaction."
  @spec restore(integer(), %{key() => map() | nil}) :: :ok
  def restore(deployment_id, snapshot) do
    keys = Map.keys(snapshot)

    Repo.delete_all(from v in EnvVar, where: v.deployment_id == ^deployment_id and v.key in ^keys)
    Repo.insert_all(EnvVar, for({_key, %{} = row} <- snapshot, do: row))
    :ok
  end

  # --- Stored variables -----------------------------------------------------

  defp defaults(%Deployment{app_template: template}),
    do: (template && template.default_env) || %{}

  # A list that is loaded is used, an empty one too. One that is not is looked up, because
  # taking it for empty would start a container without its passwords.
  defp stored(%Deployment{env_vars: vars}) when is_list(vars), do: vars
  defp stored(%Deployment{id: nil}), do: []
  defp stored(%Deployment{id: id}), do: stored(id)

  defp stored(id) when is_integer(id),
    do: Repo.all(from v in EnvVar, where: v.deployment_id == ^id, order_by: v.key)

  defp read_all(deployment) do
    {read, unreadable} =
      deployment |> stored() |> Enum.map(&read/1) |> Enum.split_with(&match?({:ok, _}, &1))

    case unreadable do
      [] -> {:ok, Enum.map(read, fn {:ok, pair} -> pair end)}
      errors -> {:error, {:undecryptable_env, for({:error, {_, [key]}} <- errors, do: key)}}
    end
  end

  defp read(%EnvVar{} = var) do
    case Crypto.read(var.value) do
      {:ok, value} -> {:ok, {var, value}}
      :error -> {:error, {:undecryptable_env, [var.key]}}
    end
  end

  defp now, do: NaiveDateTime.utc_now(:second)
end
