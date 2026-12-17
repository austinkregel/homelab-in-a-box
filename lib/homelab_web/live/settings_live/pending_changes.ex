defmodule HomelabWeb.SettingsLive.PendingChanges do
  @moduledoc """
  The unsaved changes on a Settings page.

  A page's editable fields come in groups, one per save handler. Each field is one of:

    * a value: rendered with its saved value, so it is changed when the submitted value
      differs from that. A blank is a change, and the save clears the setting;
    * a required value: rendered with its saved value, but the save never clears it, so a
      blank is not a change;
    * write-only (secrets, and fields the form never echoes): rendered blank, where blank
      means "keep the stored one", so it is changed only when something was typed;
    * a checkbox: rendered after a hidden input of the same name carrying `"false"`, so a
      box on screen always posts `"true"` or `"false"`. A box that posts nothing was not
      on screen, and is left at its saved value.

  `params` is the form as last submitted: a map of param namespace to that group's fields.
  """

  @type field :: %{
          key: String.t(),
          label: String.t(),
          kind: :value | :required | :write_only | :checkbox,
          saved: String.t()
        }

  @type group :: %{id: atom(), ns: String.t(), fields: [field()]}

  def group(id, ns, fields), do: %{id: id, ns: ns, fields: fields}

  def value(key, label, saved),
    do: field(key, label, :value, saved)

  def required(key, label, saved),
    do: field(key, label, :required, saved)

  def write_only(key, label),
    do: field(key, label, :write_only, "")

  def checkbox(key, label, saved),
    do: field(key, label, :checkbox, saved)

  defp field(key, label, kind, saved) do
    %{key: key, label: label, kind: kind, saved: to_string(saved || "")}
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
    shown(params, ns, key, field.saved)
  end

  defp changed_fields(group, params) do
    case Map.fetch(params, group.ns) do
      {:ok, submitted} when is_map(submitted) ->
        Enum.filter(group.fields, &changed_field?(&1, submitted))

      _ ->
        []
    end
  end

  defp changed_field?(%{kind: kind, key: key, saved: saved}, submitted)
       when kind in [:value, :checkbox] do
    case Map.fetch(submitted, key) do
      {:ok, value} -> value != saved
      :error -> false
    end
  end

  defp changed_field?(%{kind: :required, key: key, saved: saved}, submitted) do
    case Map.fetch(submitted, key) do
      {:ok, value} when is_binary(value) -> String.trim(value) != "" and value != saved
      _ -> false
    end
  end

  defp changed_field?(%{kind: :write_only, key: key}, submitted),
    do: Map.get(submitted, key) not in [nil, ""]
end
