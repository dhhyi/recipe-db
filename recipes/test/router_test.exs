defmodule Recipes.RouterTest do
  use ExUnit.Case

  import Plug.Conn
  import Plug.Test

  alias Recipes.{Repository, Router}

  @options Router.init([])

  setup do
    previous_mode = Application.fetch_env!(:recipes, :mode)
    Application.put_env(:recipes, :mode, :testing)
    :ok = Repository.clear()

    on_exit(fn ->
      Application.put_env(:recipes, :mode, previous_mode)
    end)
  end

  test "bulk delete is denied in production and preserves data" do
    recipe = %{"name" => "Rice Pudding"}
    assert {:ok, created} = Repository.create(recipe)

    Application.put_env(:recipes, :mode, :production)

    production =
      :delete
      |> conn("/recipes")
      |> Router.call(@options)

    assert production.status == 404
    assert %{"code" => "not-found"} = Jason.decode!(production.resp_body)
    assert {:ok, ^created} = Repository.get(created["id"])

    production_slash =
      :delete
      |> conn("/recipes/")
      |> Router.call(@options)

    assert production_slash.status == 404
    assert %{"code" => "not-found"} = Jason.decode!(production_slash.resp_body)
    assert {:ok, ^created} = Repository.get(created["id"])
  end

  test "collection HEAD is denied outside testing mode" do
    for mode <- [:production, :backup] do
      Application.put_env(:recipes, :mode, mode)

      denied =
        :head
        |> conn("/recipes")
        |> Router.call(@options)

      assert denied.status == 405
      assert ["GET, POST"] = get_resp_header(denied, "allow")
    end
  end

  test "validates complete documents and reports all input-property errors" do
    response =
      :post
      |> conn(
        "/recipes",
        Jason.encode!(%{
          "name" => " Rice ",
          "id" => nil,
          "a/b~c" => nil,
          "ingredients" => [%{"name" => "", "bad/~" => nil}]
        })
      )
      |> put_req_header("content-type", "application/json")
      |> Router.call(@options)

    assert response.status == 422
    assert ["application/problem+json; charset=utf-8"] = get_resp_header(response, "content-type")
    body = Jason.decode!(response.resp_body)
    assert body["code"] == "schema-validation-failed"
    refute Map.has_key?(body, "field")

    assert Enum.sort(Enum.map(body["errors"], & &1["pointer"])) ==
             ["/a~1b~0c", "/id", "/ingredients/0/bad~1~0"]

    response =
      :post
      |> conn(
        "/recipes",
        Jason.encode!(%{
          "name" => "  ",
          "method" => 1,
          "ingredients" => [%{"amount" => 3}, %{"name" => nil, "optional" => "yes"}]
        })
      )
      |> put_req_header("content-type", "application/json")
      |> Router.call(@options)

    assert response.status == 422
    errors = Jason.decode!(response.resp_body)["errors"]

    assert Enum.sort(Enum.map(errors, & &1["pointer"])) ==
             [
               "/ingredients/0/amount",
               "/ingredients/0/name",
               "/ingredients/1/name",
               "/ingredients/1/optional",
               "/method",
               "/name"
             ]

    assert {:ok, []} = Repository.all()
  end

  test "locates non-object JSON at the root and leaves malformed JSON locationless" do
    assert {:ok, created} = Repository.create(%{"name" => "Rice"})

    for {method, path, content_type} <- [
          {:post, "/recipes", "application/json"},
          {:patch, "/recipes/#{created["id"]}", "application/merge-patch+json"}
        ] do
      for document <- [[], nil, "Rice", 42, true] do
        response =
          method
          |> conn(path, Jason.encode!(document))
          |> put_req_header("content-type", content_type)
          |> Router.call(@options)

        assert response.status == 400
        body = Jason.decode!(response.resp_body)
        assert body["code"] == "invalid-json-object"
        assert body["errors"] == [%{"pointer" => "", "detail" => "Expected a JSON object"}]
        refute Map.has_key?(body, "field")
      end

      malformed =
        method
        |> conn(path, "{")
        |> put_req_header("content-type", content_type)
        |> Router.call(@options)

      assert malformed.status == 400
      body = Jason.decode!(malformed.resp_body)
      assert body["code"] == "invalid-json"
      refute Map.has_key?(body, "field")
      refute Map.has_key?(body, "errors")
    end

    assert {:ok, ^created} = Repository.get(created["id"])
  end

  test "patch validates merged content and preserves metadata on rejection and no-op" do
    assert {:ok, created} =
             Repository.create(%{
               "name" => " Rice ",
               "ingredients" => [%{"name" => " Rice ", "amount" => nil, "optional" => false}],
               "method" => "Cook"
             })

    assert created["name"] == "Rice"

    request = fn patch ->
      :patch
      |> conn("/recipes/#{created["id"]}", Jason.encode!(patch))
      |> put_req_header("content-type", "application/merge-patch+json")
      |> Router.call(@options)
    end

    assert request.(%{"id" => nil}).status == 422
    removed_name = request.(%{"name" => nil})
    assert removed_name.status == 422

    assert [%{"pointer" => "/name", "detail" => "Required property."}] =
             Jason.decode!(removed_name.resp_body)["errors"]

    assert request.(%{"ingredients" => [%{"name" => "Rice", "amount" => 42}]}).status == 422
    assert {:ok, ^created} = Repository.get(created["id"])
    assert Jason.decode!(request.(%{}).resp_body) == created

    updated =
      request.(%{"method" => nil, "ingredients" => [%{"name" => " Salt ", "unit" => nil}]})

    assert updated.status == 200
    document = Jason.decode!(updated.resp_body)
    assert document["id"] == created["id"]
    assert document["createdAt"] == created["createdAt"]
    assert document["updatedAt"] != created["updatedAt"]
    refute Map.has_key?(document, "method")
    assert document["ingredients"] == [%{"name" => "Salt", "unit" => nil}]
  end

  test "ingredient strings are normalized on writes while other values and method are preserved" do
    method = "  First line\n    Second line  \n"

    ingredients = [
      %{"name" => " Rice ", "amount" => " 2 ", "unit" => " cups ", "optional" => false},
      %{"name" => "\tSalt\n", "amount" => "  ", "unit" => nil},
      %{"name" => " Pepper ", "unit" => "\t"}
    ]

    response =
      :post
      |> conn(
        "/recipes",
        Jason.encode!(%{"name" => " Meal ", "method" => method, "ingredients" => ingredients})
      )
      |> put_req_header("content-type", "application/json")
      |> Router.call(@options)

    assert response.status == 201
    created = Jason.decode!(response.resp_body)
    assert created["name"] == "Meal"
    assert created["method"] == method

    assert created["ingredients"] == [
             %{"name" => "Rice", "amount" => "2", "unit" => "cups", "optional" => false},
             %{"name" => "Salt", "amount" => "", "unit" => nil},
             %{"name" => "Pepper", "unit" => ""}
           ]

    patch =
      :patch
      |> conn(
        "/recipes/#{created["id"]}",
        Jason.encode!(%{
          "ingredients" => [%{"name" => " Beans ", "amount" => " 1 ", "unit" => "  "}]
        })
      )
      |> put_req_header("content-type", "application/merge-patch+json")
      |> Router.call(@options)

    assert patch.status == 200
    updated = Jason.decode!(patch.resp_body)
    assert updated["ingredients"] == [%{"name" => "Beans", "amount" => "1", "unit" => ""}]
    assert updated["method"] == method
    assert updated["name"] == "Meal"
    assert updated["createdAt"] == created["createdAt"]
  end

  test "rejects all invalid ingredient names and types without writing" do
    assert {:ok, created} =
             Repository.create(%{"name" => "Meal", "ingredients" => [%{"name" => "Rice"}]})

    invalid = [
      %{"name" => ""},
      %{"name" => " \t "},
      %{"amount" => 1, "unit" => false},
      %{"name" => nil},
      %{"name" => 42}
    ]

    for {method, path, content_type, document} <- [
          {:post, "/recipes", "application/json", %{"name" => "New", "ingredients" => invalid}},
          {:patch, "/recipes/#{created["id"]}", "application/merge-patch+json",
           %{"ingredients" => invalid}}
        ] do
      response =
        method
        |> conn(path, Jason.encode!(document))
        |> put_req_header("content-type", content_type)
        |> Router.call(@options)

      assert response.status == 422
      body = Jason.decode!(response.resp_body)
      assert body["code"] == "schema-validation-failed"
      refute Map.has_key?(body, "field")

      assert Enum.sort(Enum.map(body["errors"], & &1["pointer"])) == [
               "/ingredients/0/name",
               "/ingredients/1/name",
               "/ingredients/2/amount",
               "/ingredients/2/name",
               "/ingredients/2/unit",
               "/ingredients/3/name",
               "/ingredients/4/name"
             ]

      assert Enum.all?(body["errors"], &(is_binary(&1["detail"]) and &1["detail"] != ""))
      assert {:ok, ^created} = Repository.get(created["id"])
      assert {:ok, [^created]} = Repository.all()
    end
  end

  test "backup mode exposes read-only maintenance inventory and rejects application writes" do
    assert {:ok, recipe} = Repository.create(%{"name" => "Rice Pudding"})
    Application.put_env(:recipes, :mode, :backup)

    for suffix <- ["", "/"] do
      status =
        :get
        |> conn("/maintenance/status#{suffix}")
        |> Router.call(@options)

      assert status.status == 200
      assert %{"service" => "recipes", "mode" => "backup"} = Jason.decode!(status.resp_body)

      ids =
        :get
        |> conn("/maintenance/recipe-ids#{suffix}")
        |> Router.call(@options)

      assert Jason.decode!(ids.resp_body) == %{"recipeIds" => [recipe["id"]]}
    end

    for request <- [
          conn(:post, "/recipes", Jason.encode!(%{"name" => "New Recipe"})),
          conn(:delete, "/recipes"),
          conn(:delete, "/recipes/"),
          conn(:patch, "/recipes/#{recipe["id"]}", Jason.encode!(%{"name" => "Changed"}))
        ] do
      response = Router.call(request, @options)
      assert response.status == 503
      assert %{"code" => "maintenance-mode"} = Jason.decode!(response.resp_body)
    end

    assert {:ok, ^recipe} = Repository.get(recipe["id"])

    Application.put_env(:recipes, :mode, :production)

    for path <- [
          "/maintenance/status",
          "/maintenance/status/",
          "/maintenance/recipe-ids",
          "/maintenance/recipe-ids/"
        ] do
      response = :get |> conn(path) |> Router.call(@options)
      assert response.status == 404
      assert %{"code" => "not-found"} = Jason.decode!(response.resp_body)
    end
  end
end
