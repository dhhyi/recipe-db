defmodule Recipes.Schema do
  @moduledoc """
  Loads the editable recipe schema and formats validation errors.
  """

  alias ExJsonSchema.Validator
  alias ExJsonSchema.Validator.Error

  def load!(path \\ Application.app_dir(:recipes, "priv/recipe.schema.json")) do
    schema = path |> File.read!() |> Jason.decode!()

    unless is_map(schema) and schema["$schema"] == "http://json-schema.org/draft-07/schema#" do
      raise "Recipe schema must be a JSON Schema Draft 7 object"
    end

    ensure_local_refs!(schema)
    resolved = ExJsonSchema.Schema.resolve(schema)
    Application.put_env(:recipes, :recipe_schema, resolved)
    :ok
  end

  def validate_input(document) do
    schema = Application.fetch_env!(:recipes, :recipe_schema).schema
    errors = unknown_properties(document, schema["properties"], "")

    errors =
      case document["ingredients"] do
        ingredients when is_list(ingredients) ->
          ingredient_properties = schema["definitions"]["ingredient"]["properties"]

          errors ++
            (ingredients
             |> Enum.with_index()
             |> Enum.flat_map(fn {ingredient, index} ->
               unknown_properties(ingredient, ingredient_properties, "/ingredients/#{index}")
             end))

        _ ->
          errors
      end

    result(errors)
  end

  def validate(document) do
    schema = Application.fetch_env!(:recipes, :recipe_schema)

    unknown =
      case validate_input(document) do
        :ok -> []
        {:error, {:schema_validation, errors}} -> errors
      end

    errors =
      case Validator.validate(schema, document, error_formatter: false) do
        :ok -> []
        {:error, errors} -> Enum.flat_map(errors, &format_error/1)
      end

    result(unknown ++ errors)
  end

  defp format_error(%Error{error: %Error.AdditionalProperties{}}), do: []

  defp format_error(%Error{error: %Error.Required{missing: missing}, path: path}) do
    Enum.map(missing, fn name ->
      %{"pointer" => pointer(path) <> "/" <> escape(name), "detail" => "Required property."}
    end)
  end

  defp format_error(%Error{error: %Error.Type{expected: expected}, path: path}) do
    [%{"pointer" => pointer(path), "detail" => "Expected " <> Enum.join(expected, " or ") <> "."}]
  end

  defp format_error(%Error{error: %Error.MinLength{}, path: path}) do
    [%{"pointer" => pointer(path), "detail" => "Must not be empty."}]
  end

  defp format_error(error) do
    [{detail, path}] = Error.StringFormatter.format([error])
    [%{"pointer" => pointer(path), "detail" => detail}]
  end

  defp pointer("#" <> path), do: path
  defp escape(value), do: value |> String.replace("~", "~0") |> String.replace("/", "~1")

  defp unknown_properties(document, properties, path) when is_map(document) do
    document
    |> Map.keys()
    |> Enum.reject(&Map.has_key?(properties, &1))
    |> Enum.sort()
    |> Enum.map(&%{"pointer" => path <> "/" <> escape(&1), "detail" => "Unknown property."})
  end

  defp unknown_properties(_, _, _), do: []

  defp result([]), do: :ok
  defp result(errors), do: {:error, {:schema_validation, errors}}

  defp ensure_local_refs!(value) when is_map(value) do
    Enum.each(value, fn
      {"$ref", "#" <> _} ->
        :ok

      {"$ref", _} ->
        raise "Recipe schema references must be local"

      {key, id} when key in ["$id", "id"] and is_binary(id) ->
        unless String.starts_with?(id, "#"), do: raise("Recipe schema identifiers must be local")

      {_, child} ->
        ensure_local_refs!(child)
    end)
  end

  defp ensure_local_refs!(value) when is_list(value), do: Enum.each(value, &ensure_local_refs!/1)
  defp ensure_local_refs!(_value), do: :ok
end
