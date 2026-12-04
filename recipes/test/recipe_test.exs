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

end
