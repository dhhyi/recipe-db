defmodule Recipes.Recipe do
  @moduledoc """
  Validates recipe documents and applies JSON Merge Patch updates.
  """

  @type document :: %{String.t() => Jason.OrderedObject.value()}
  @core_fields ["name", "ingredients", "method"]

  @spec new_id() :: String.t()
  def new_id, do: Uniq.UUID.uuid4()

  def normalize(document) do
    document = trim_strings(document, ["name"])

    case document do
      %{"ingredients" => ingredients} when is_list(ingredients) ->
        Map.put(document, "ingredients", Enum.map(ingredients, &normalize_ingredient/1))

      _ ->
        document
    end
  end

  defp normalize_ingredient(ingredient) when is_map(ingredient),
    do: trim_strings(ingredient, ["name", "amount", "unit"])

  defp normalize_ingredient(ingredient), do: ingredient

  defp trim_strings(document, fields) do
    Enum.reduce(fields, document, fn field, result ->
      case result do
        %{^field => value} when is_binary(value) -> Map.put(result, field, String.trim(value))
        _ -> result
      end
    end)
  end

  @spec core_changed?(document(), document()) :: boolean()
  def core_changed?(before_document, after_document) do
    Enum.any?(
      @core_fields,
      &(Map.get(before_document, &1) != Map.get(after_document, &1))
    )
  end

  @spec merge_patch(Jason.OrderedObject.value(), Jason.OrderedObject.value()) ::
          Jason.OrderedObject.value()
  def merge_patch(target, patch) when is_map(patch) do
    target = if is_map(target), do: target, else: %{}

    Enum.reduce(patch, target, fn
      {key, nil}, result -> Map.delete(result, key)
      {key, value}, result -> Map.put(result, key, merge_patch(Map.get(result, key), value))
    end)
  end

  def merge_patch(_target, patch), do: patch
end
