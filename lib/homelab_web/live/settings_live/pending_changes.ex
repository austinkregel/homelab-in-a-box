defmodule HomelabWeb.SettingsLive.PendingChanges do
  @moduledoc """
  The unsaved changes on a Settings page.

  A page's editable fields come in groups, one per save handler. Each field is one of:

    * a value: rendered with its saved value, so it is changed when the submitted value
      differs from that;
    * write-only (secrets, and fields the form never echoes): rendered blank, where blank
      means "keep the stored one", so it is changed only when something was typed;
    * a checkbox: an unchecked box posts nothing, so it is read as "false" only when its
      group's save would write it (`written?`), and otherwise left at its saved value.

  `params` is the form as last submitted: a map of param namespace to that group's fields.
  """

  @type field :: %{
          key: String.t(),
          label: String.t(),
          kind: :value | :write_only | :checkbox,
          saved: String.t(),
          written?: (map() -> boolean()),
          rendered?: (map() -> boolean())
        }

  @type group :: %{id: atom(), ns: String.t(), fields: [field()]}

  def group(id, ns, fields), do: %{id: id, ns: ns, fields: fields}

  def value(key, label, saved),
    do: field(key, label, :value, saved)

  def write_only(key, label),
    do: field(key, label, :write_only, "")

  @doc """
  `written?` mirrors when the group's save writes the box; `rendered?` says whether the
  box is on screen whenever `written?` is false (it defaults to `written?`).
  """
  def checkbox(key, label, saved, written?, rendered? \\ nil) do
    key
    |> field(label, :checkbox, saved)
    |> Map.merge(%{written?: written?, rendered?: rendered? || written?})
  end

  defp field(key, label, kind, saved) do
    %{
      key: key,
      label: label,
      kind: kind,
      saved: to_string(saved || ""),
      written?: fn _ -> true end,
      rendered?: fn _ -> true end
    }
  end

  @doc "The label of every changed field, in page order."
  def changes(groups, params) do
    for group <- groups, field <- changed_fields(group, params), do: field.label
  end

  def changed?(group, params), do: changed_fields(group, params) != []

  @doc """
  The submitted params of `groups` alone, so a page can keep what was typed into a group
  whose save failed and drop the rest.
  """
  def only(groups, params) do
    Enum.reduce(groups, %{}, fn group, acc ->
      submitted = Map.get(params, group.ns, %{})
      kept = Map.take(submitted, Enum.map(group.fields, & &1.key))
      Map.update(acc, group.ns, kept, &Map.merge(&1, kept))
    end)
  end

  @doc """
  What the form shows for a value or checkbox field: the submitted value, else `saved`.
  Write-only fields are never echoed back.
  """
  def shown(params, ns, key, saved) do
    case params do
      %{^ns => %{^key => value}} -> value
      _ -> saved
    end
  end

  @doc ~s(A checkbox's state as the form shows it, `"true"` or `"false"`.)
  def shown_checkbox(params, %{ns: ns} = group, key) do
    field = Enum.find(group.fields, &(&1.key == key))

    case params do
      %{^ns => submitted} -> checkbox_value(field, submitted) || field.saved
      _ -> field.saved
    end
  end

  defp changed_fields(group, params) do
    case Map.fetch(params, group.ns) do
      {:ok, submitted} when is_map(submitted) ->
        Enum.filter(group.fields, &changed_field?(&1, submitted))

      _ ->
        []
    end
  end

  defp changed_field?(%{kind: :value, key: key, saved: saved}, submitted) do
    case Map.fetch(submitted, key) do
      {:ok, value} -> value != saved
      :error -> false
    end
  end

  defp changed_field?(%{kind: :write_only, key: key}, submitted),
    do: Map.get(submitted, key) not in [nil, ""]

  defp changed_field?(%{kind: :checkbox} = field, submitted) do
    field.written?.(submitted) and checkbox_value(field, submitted) != field.saved
  end

  defp checkbox_value(field, submitted) do
    cond do
      Map.has_key?(submitted, field.key) -> Map.fetch!(submitted, field.key)
      field.written?.(submitted) or field.rendered?.(submitted) -> "false"
      true -> nil
    end
  end
end
