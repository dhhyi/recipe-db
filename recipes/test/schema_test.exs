defmodule Recipes.SchemaTest do
  use ExUnit.Case

  alias Recipes.Schema

  test "requires a nonblank string name while allowing nullable optional values" do
    for document <- [%{}, %{"name" => nil}, %{"name" => 2}, %{"name" => " \t "}] do
      assert {:error, {:schema_validation, errors}} =
               document |> Recipes.Recipe.normalize() |> Schema.validate()

      assert Enum.any?(errors, &(&1["pointer"] == "/name"))
    end

    assert :ok =
             Schema.validate(%{
               "name" => "Recipe",
               "method" => nil,
               "ingredients" => [
                 %{"name" => "Rice", "amount" => nil, "unit" => nil, "optional" => nil}
               ]
             })

    assert :ok = Schema.validate(%{"name" => "Recipe", "ingredients" => nil})
  end

  test "missing, malformed, invalid and remote schemas fail loading" do
    path = Path.join(System.tmp_dir!(), "recipe-schema-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(path) end)
    assert_raise File.Error, fn -> Schema.load!(path) end
    File.write!(path, "{")
    assert_raise Jason.DecodeError, fn -> Schema.load!(path) end
    File.write!(path, ~s({"$schema":"http://json-schema.org/draft-07/schema#","type":3}))
    assert_raise ExJsonSchema.Schema.InvalidSchemaError, fn -> Schema.load!(path) end

    File.write!(
      path,
      ~s({"$schema":"http://json-schema.org/draft-07/schema#","$ref":"https://example.com/schema"})
    )

    assert_raise RuntimeError, fn -> Schema.load!(path) end

    File.write!(
      path,
      ~s({"$schema":"http://json-schema.org/draft-07/schema#","$ref":"#/missing"})
    )

    assert_raise ExJsonSchema.Schema.InvalidReferenceError, fn -> Schema.load!(path) end
  end
end
