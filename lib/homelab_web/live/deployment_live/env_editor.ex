defmodule HomelabWeb.DeploymentLive.EnvEditor do
  @moduledoc """
  The unsaved edits of a deployment's environment.

  The rows are kept on the server, so that the page never has to be sent the value of a
  saved secret. Such a row's `value` is nil until the operator asks to see it, and leaving
  its input empty keeps what is saved.

  A row HIAB set is `locked?` until the operator has confirmed a change to it.
  """

  alias Homelab.Deployments.Environment

  # The rows hold values.
  @derive {Inspect, only: [:next_id]}
  defstruct rows: [], removed: [], next_id: 0

  @typedoc """
  `saved` is the variable as it is stored, nil for a new one. `known` is its saved value,
  nil while the page has not been given it.
  """
  @type row :: %{
          id: non_neg_integer(),
          saved: Environment.row() | nil,
          known: String.t() | nil,
          key: String.t(),
          value: String.t() | nil,
          secret: boolean(),
          revealed?: boolean(),
          locked?: boolean()
        }

  @type t :: %__MODULE__{
          rows: [row()],
          removed: [Environment.row()],
          next_id: non_neg_integer()
        }

  @doc "An editor of the variables that `Homelab.Deployments.Environment.rows/1` lists."
  @spec open([Environment.row()]) :: t()
  def open(saved) do
    rows = for {row, id} <- Enum.with_index(saved), do: row(id, row)
    %__MODULE__{rows: rows, next_id: length(rows)}
  end

  defp row(id, saved) do
    %{
      id: id,
      saved: saved,
      known: saved.value,
      key: saved.key,
      value: saved.value,
      secret: saved.secret,
      revealed?: false,
      locked?: saved.from == :platform
    }
  end

  @doc "The row with `id`, or nil."
  @spec get(t(), non_neg_integer()) :: row() | nil
  def get(editor, id), do: Enum.find(editor.rows, &(&1.id == id))

  @doc "Adds an empty row, whose variable starts out secret."
  @spec add(t()) :: t()
  def add(%{rows: rows, next_id: id} = editor) do
    new = %{
      id: id,
      saved: nil,
      known: nil,
      key: "",
      value: "",
      secret: true,
      revealed?: false,
      locked?: false
    }

    %{editor | rows: rows ++ [new], next_id: id + 1}
  end

  @doc """
  Takes over what was typed: a map of a row's id to its `"key"` and `"value"`, and
  `"known"` when the page had the row's saved value.
  """
  @spec type(t(), map()) :: t()
  def type(editor, params) do
    rows =
      Enum.map(editor.rows, fn row ->
        case params[to_string(row.id)] do
          %{} = typed when not row.locked? -> row |> type_key(typed) |> type_value(typed)
          _ -> row
        end
      end)

    %{editor | rows: rows}
  end

  defp type_key(row, typed) do
    if renamable?(row), do: put_key(row, typed), else: row
  end

  defp put_key(row, %{"key" => key}) when is_binary(key), do: %{row | key: key}
  defp put_key(row, _typed), do: row

  defp type_value(%{saved: %{}, known: nil} = row, %{"value" => ""}), do: %{row | value: nil}

  # Sent before the page had the value that Show asked for: the input was still empty.
  defp type_value(%{saved: %{}} = row, %{"value" => ""} = typed)
       when not is_map_key(typed, "known"),
       do: row

  defp type_value(row, %{"value" => value}) when is_binary(value),
    do: %{row | value: line_ends(value, row.value)}

  defp type_value(row, _typed), do: row

  # A browser may send the lines of a textarea with carriage returns that were not there.
  defp line_ends(value, before) do
    if String.contains?(before || "", "\r"),
      do: value,
      else: String.replace(value, "\r\n", "\n")
  end

  @doc "Marks a variable secret, or takes the mark away."
  @spec toggle_secret(t(), non_neg_integer()) :: t()
  def toggle_secret(editor, id), do: update(editor, id, &%{&1 | secret: not &1.secret})

  @doc """
  Whether a row's mark can be changed: not that of a variable that only the catalog sets,
  because the mark is kept with the deployment's own value.
  """
  @spec markable?(row()) :: boolean()
  def markable?(%{saved: %{from: :catalog}, value: value, known: known}), do: value != known
  def markable?(_row), do: true

  @doc """
  Whether a row's variable can be renamed: not one that is in the catalog, whose name is the
  catalog's, or one that the app is refused without.
  """
  @spec renamable?(row()) :: boolean()
  def renamable?(%{saved: nil}), do: true
  def renamable?(%{saved: saved}), do: not saved.in_catalog? and not saved.required?

  @doc "Whether the deployment's own value can be taken away."
  @spec removable?(row()) :: boolean()
  def removable?(%{saved: %{from: from, required?: true}}), do: from == :catalog
  def removable?(_row), do: true

  @doc "Whether the row's value has to be looked up before it can be shown."
  @spec unknown?(row()) :: boolean()
  def unknown?(%{saved: saved, value: value}), do: saved != nil and is_nil(value)

  @doc "Shows a row's value. `saved` is the stored one, for a row that is `unknown?/1`."
  @spec show(t(), non_neg_integer(), String.t() | nil) :: t()
  def show(editor, id, saved \\ nil) do
    update(editor, id, fn row ->
      if unknown?(row),
        do: %{row | known: saved, value: saved, revealed?: true},
        else: %{row | revealed?: true}
    end)
  end

  @doc "Masks a row's value again. A saved one that was not changed is forgotten."
  @spec hide(t(), non_neg_integer()) :: t()
  def hide(editor, id) do
    update(editor, id, fn
      %{saved: %{secret: true}, value: value, known: value} = row ->
        %{row | known: nil, value: nil, revealed?: false}

      row ->
        %{row | revealed?: false}
    end)
  end

  @doc "Lets a variable HIAB set be changed."
  @spec unlock(t(), non_neg_integer()) :: t()
  def unlock(editor, id), do: update(editor, id, &%{&1 | locked?: false})

  @doc "Removes a row. One whose variable is in the catalog goes back to the catalog's value."
  @spec remove(t(), non_neg_integer()) :: t()
  def remove(editor, id) do
    case get(editor, id) do
      nil ->
        editor

      %{saved: %{from: from} = saved} when from != :catalog ->
        rows = Enum.flat_map(editor.rows, &if(&1.id == id, do: reset(&1), else: [&1]))
        %{editor | rows: rows, removed: [saved | editor.removed]}

      %{saved: %{} = saved} ->
        update(editor, id, fn _row -> row(id, saved) end)

      _new ->
        %{editor | rows: Enum.reject(editor.rows, &(&1.id == id))}
    end
  end

  defp reset(%{id: id, saved: %{in_catalog?: true} = saved}) do
    default = saved.default

    [
      row(id, %{
        saved
        | from: :catalog,
          value: default,
          default: nil,
          secret: is_nil(default),
          readable?: true
      })
    ]
  end

  defp reset(_row), do: []

  defp update(editor, id, fun),
    do: %{editor | rows: Enum.map(editor.rows, &if(&1.id == id, do: fun.(&1), else: &1))}

  # --- What saving does -----------------------------------------------------

  @doc "The edits as changes for `Homelab.Deployments.Environment.apply/2`."
  @spec changes(t()) :: [Environment.change()]
  def changes(editor) do
    edits = Enum.flat_map(editor.rows, &row_changes/1)
    put = for {:put, key, _value, _opts} <- edits, do: key

    removed = for %{key: key} <- editor.removed, do: {:delete, key}
    Enum.reject(removed ++ edits, &(match?({:delete, _}, &1) and elem(&1, 1) in put))
  end

  defp row_changes(%{saved: nil} = row) do
    if name(row) == "", do: [], else: [{:put, name(row), row.value, secret: row.secret}]
  end

  defp row_changes(%{saved: saved} = row) do
    name = name(row)
    put = {:put, name, row.value, secret: row.secret}

    case {name != saved.key, edited?(row)} do
      {true, true} -> [{:delete, saved.key}, put]
      {true, false} -> [{:rename, saved.key, name} | mark(row, name)]
      {false, true} -> [put]
      {false, false} -> mark(row, name)
    end
  end

  defp mark(%{saved: %{from: :catalog}}, _name), do: []
  defp mark(%{secret: same, saved: %{secret: same}}, _name), do: []
  defp mark(row, name), do: [{:mark, name, row.secret}]

  defp edited?(%{value: nil}), do: false
  defp edited?(%{value: value, known: known}), do: value != known

  @doc "The edits in words, one for each."
  @spec labels(t()) :: [String.t()]
  def labels(editor) do
    removed = Map.new(editor.removed, &{&1.key, &1})

    gone =
      for {:delete, key} <- changes(editor), is_map_key(removed, key) do
        case removed[key] do
          %{in_catalog?: false} -> "#{key} removed"
          %{default: nil} -> "#{key} reset to the catalog's value"
          %{default: default} -> "#{key} reset to #{default}"
        end
      end

    (gone ++ Enum.flat_map(editor.rows, &row_labels(&1, removed))) |> Enum.sort()
  end

  defp row_labels(%{saved: nil} = row, removed) do
    case name(row) do
      "" -> []
      key when is_map_key(removed, key) -> ["#{key} changed"]
      key -> ["#{key} added"]
    end
  end

  defp row_labels(%{saved: saved} = row, _removed) do
    name = name(row)

    List.flatten([
      if(name != saved.key, do: "#{saved.key} renamed to #{name}", else: []),
      if(edited?(row), do: "#{name} changed", else: []),
      if(saved.from != :catalog and row.secret != saved.secret,
        do: if(row.secret, do: "#{name} marked secret", else: "#{name} no longer secret"),
        else: []
      )
    ])
  end

  @doc "Whether saving changes what the container runs with, and not only what is masked."
  @spec recreates?(t()) :: boolean()
  def recreates?(editor), do: Enum.any?(changes(editor), &(elem(&1, 0) != :mark))

  @doc "The name typed for a row's variable."
  @spec name(row()) :: String.t()
  def name(row), do: String.trim(row.key)
end
