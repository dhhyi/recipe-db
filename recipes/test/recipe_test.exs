defmodule Recipes.RecipeTest do
  use ExUnit.Case, async: true

  alias Recipes.Recipe

  test "detects changes to effective core values" do
    original = %{"name" => "Rice Pudding", "ingredients" => [%{"name" => "Rice"}]}

    refute Recipe.core_changed?(original, Map.put(original, "method", nil))
    refute Recipe.core_changed?(original, Map.put(original, "name", "Rice Pudding"))
    refute Recipe.core_changed?(original, Map.put(original, "metadata", "value"))

    assert Recipe.core_changed?(
             original,
             Map.put(original, "ingredients", [%{"name" => "Milk"}, %{"name" => "Rice"}])
           )
  end

  test "merge patch recursively merges objects, removes nulls and replaces arrays" do
    assert Recipe.merge_patch(
             %{"object" => %{"a" => 1, "b" => 2}, "array" => [1, 2]},
             %{"object" => %{"a" => nil, "c" => 3}, "array" => [4]}
           ) == %{"object" => %{"b" => 2, "c" => 3}, "array" => [4]}
  end
end
