package recipes;

import static io.restassured.RestAssured.given;
import static org.hamcrest.Matchers.equalTo;
import static org.hamcrest.Matchers.everyItem;
import static org.hamcrest.Matchers.hasItem;
import static org.hamcrest.Matchers.hasItems;
import static org.hamcrest.Matchers.hasKey;
import static org.hamcrest.Matchers.hasSize;
import static org.hamcrest.Matchers.isEmptyOrNullString;
import static org.hamcrest.Matchers.matchesPattern;
import static org.hamcrest.Matchers.not;
import static org.hamcrest.Matchers.startsWith;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.restassured.RestAssured;
import io.restassured.http.ContentType;
import io.restassured.response.ValidatableResponse;
import java.time.Instant;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

class RecipesTest {
  private static final String JSON = "application/json";
  private static final String MERGE_PATCH = "application/merge-patch+json";
  private static final String UUID_V4 = "[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}";
  private static final String RFC3339_MICROSECONDS = "\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}\\.\\d{6}Z";

  @BeforeAll
  static void configureApi() {
    RestAssured.baseURI = System.getenv()
        .getOrDefault("REST_API", "http://localhost:3000");
  }

  @BeforeEach
  void clearRecipes() {
    given().header("Connection", "close")
        .delete("/recipes")
        .then()
        .statusCode(204);

    given().header("Connection", "close")
        .get("/recipes")
        .then()
        .statusCode(200)
        .body("", hasSize(0));
  }

  @Test
  void collectionHeadIsEmptyAndDoesNotLoadOrChangeRecipes() {
    given().header("Connection", "close")
        .head("/recipes")
        .then()
        .statusCode(204)
        .body(equalTo(""));

    given().header("Connection", "close")
        .get("/recipes")
        .then()
        .statusCode(200)
        .body("", hasSize(0));
  }

  @Test
  void collectionCreateAndTestingResetSupportBothRoutes() {
    for (String resetPath : new String[]{"/recipes", "/recipes/"}) {
      given().header("Connection", "close")
          .contentType(ContentType.JSON)
          .body("{\"name\":\"Rice Pudding\"}")
          .post("/recipes/")
          .then()
          .statusCode(201)
          .body("name", equalTo("Rice Pudding"));

      given().header("Connection", "close")
          .delete(resetPath)
          .then()
          .statusCode(204);

      given().header("Connection", "close")
          .get("/recipes")
          .then()
          .statusCode(200)
          .body("", hasSize(0));
    }
  }

  private static String createRecipe(String body) {
    var response = given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body(body)
        .post("/recipes")
        .then()
        .statusCode(201)
        .contentType(startsWith("application/json"))
        .body("id", matchesPattern(UUID_V4))
        .body("createdAt", matchesPattern(RFC3339_MICROSECONDS))
        .body("updatedAt", matchesPattern(RFC3339_MICROSECONDS))
        .extract()
        .response();
    assertEquals(response.jsonPath()
        .getString("createdAt"),
        response.jsonPath()
            .getString("updatedAt"));
    return response.path("id");
  }

  private static void assertValidationErrors(ValidatableResponse response, String... pointers) {
    response.statusCode(422)
        .contentType(startsWith("application/problem+json"))
        .body("type", equalTo("about:blank"))
        .body("title", equalTo("Unprocessable Content"))
        .body("status", equalTo(422))
        .body("detail", equalTo("Recipe validation failed."))
        .body("code", equalTo("schema-validation-failed"))
        .body("$", not(hasKey("field")))
        .body("errors.pointer", hasItems(pointers))
        .body("errors.detail", everyItem(not(isEmptyOrNullString())));
  }

  @Test
  void rejectsInvalidCreateRequests() {
    assertValidationErrors(given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body("""
            {
              "id": null,
              "name": "Rice Pudding",
              "a/b~c": 4
            }
            """)
        .post("/recipes")
        .then()
        .body("errors", hasSize(2)), "/id", "/a~1b~0c");

    given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body("[\"Rice Pudding\"]")
        .post("/recipes")
        .then()
        .statusCode(400)
        .contentType(startsWith("application/problem+json"))
        .body("status", equalTo(400))
        .body("code", equalTo("invalid-json-object"))
        .body("$", not(hasKey("field")))
        .body("errors", hasSize(1))
        .body("errors[0].pointer", equalTo(""))
        .body("errors[0].detail", equalTo("Expected a JSON object"));

    for (String body : new String[]{"{}", "{\"name\":null}", "{\"name\":\"\"}", "{\"name\":\"  \"}",
        "{\"name\":42}"}) {
      var response = given().header("Connection", "close")
          .contentType(ContentType.JSON)
          .body(body)
          .post("/recipes")
          .then();
      assertValidationErrors(response, "/name");
      assertEquals(1, response.extract()
          .response()
          .getHeaders()
          .getValues("Content-Type")
          .size());
    }

    given().header("Connection", "close")
        .get("/recipes")
        .then()
        .statusCode(200)
        .body("", hasSize(0));
  }

  @Test
  void rejectsNonStringIngredientAmountsForDirectCallers() {
    assertValidationErrors(given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body("""
            {
              "name": "Invalid amounts",
              "ingredients": [
                {"name": "numeric", "amount": 2},
                {"name": "object", "amount": {"quantity": 1}},
                {"name": "boolean", "amount": true}
              ]
            }
            """)
        .post("/recipes")
        .then()
        .body("errors", hasSize(3)), "/ingredients/0/amount", "/ingredients/1/amount",
        "/ingredients/2/amount");

    String recipeId = createRecipe("""
        {"name":"Valid amounts","ingredients":[{"name":"Rice","amount":"2"}]}
        """);
    var before = given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .extract()
        .jsonPath()
        .getMap("$");

    assertValidationErrors(given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("""
            {
              "ingredients": [
                {"name": "fraction", "amount": 0.5}
              ]
            }
            """)
        .patch("/recipes/{id}", recipeId)
        .then(), "/ingredients/0/amount");

    assertEquals(before, given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .extract()
        .jsonPath()
        .getMap("$"));
  }

  @Test
  void rejectsClientSuppliedServerOwnedFieldsIncludingNull() {
    for (String field : new String[]{"id", "createdAt", "updatedAt"}) {
      for (String value : new String[]{"null", "\"client value\""}) {
        assertValidationErrors(given().header("Connection", "close")
            .contentType(ContentType.JSON)
            .body("{\"name\":\"Rice Pudding\",\"" + field + "\":" + value + "}")
            .post("/recipes")
            .then(), "/" + field);

        String recipeId = createRecipe("{\"name\":\"Rice Pudding\"}");
        var before = given().header("Connection", "close")
            .get("/recipes/{id}", recipeId)
            .then().statusCode(200).extract().jsonPath().getMap("$");
        assertValidationErrors(given().header("Connection", "close")
            .contentType(MERGE_PATCH)
            .body("{\"" + field + "\":" + value + "}")
            .patch("/recipes/{id}", recipeId)
            .then(), "/" + field);
        assertEquals(before, given().header("Connection", "close")
            .get("/recipes/{id}", recipeId)
            .then().statusCode(200).extract().jsonPath().getMap("$"));
      }
    }
  }

  @Test
  void advancesUpdatedAtOnlyForEffectiveCoreChanges() throws InterruptedException {
    String recipeId = createRecipe("""
        {"name":"Rice Pudding","method":"Cook",
         "ingredients":[{"name":"Rice"},{"name":"Milk"}]}
        """);
    var created = given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then().statusCode(200).extract().response();
    Thread.sleep(2);
    given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{\"name\":\" Rice Pudding \",\"method\":\"Cook\"}")
        .patch("/recipes/{id}", recipeId)
        .then().statusCode(200)
        .body("updatedAt", equalTo(created.path("updatedAt")));

    Thread.sleep(2);
    var reordered = given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{\"ingredients\":[{\"name\":\"Milk\"},{\"name\":\"Rice\"}]}")
        .patch("/recipes/{id}", recipeId)
        .then().statusCode(200)
        .body("createdAt", equalTo(created.path("createdAt")))
        .extract().response();
    assertNotEquals(created.jsonPath().getString("updatedAt"),
        reordered.jsonPath().getString("updatedAt"));
    assertTrue(Instant.parse(reordered.jsonPath().getString("updatedAt"))
        .isAfter(Instant.parse(created.jsonPath().getString("updatedAt"))));

    Thread.sleep(2);
    var changed = given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{\"ingredients\":[{\"name\":\"Milk\",\"optional\":true},{\"name\":\"Rice\"}]}")
        .patch("/recipes/{id}", recipeId)
        .then().statusCode(200).extract().response();
    assertNotEquals(reordered.jsonPath().getString("updatedAt"),
        changed.jsonPath().getString("updatedAt"));

    Thread.sleep(2);
    var cleared = given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{\"method\":null}")
        .patch("/recipes/{id}", recipeId)
        .then().statusCode(200)
        .body("$", not(hasKey("method")))
        .body("createdAt", equalTo(created.path("createdAt")))
        .extract().response();
    assertNotEquals(changed.jsonPath().getString("updatedAt"),
        cleared.jsonPath().getString("updatedAt"));
  }

  @Test
  void rejectsUnsupportedWritesAndPreservesTheRecipe() {
    String recipeId = createRecipe("""
        {"name":"Rice Pudding","method":"Cook"}
        """);
    var before = given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then().statusCode(200).extract().jsonPath().getMap("$");

    given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body("{\"name\":\"Updated\"}")
        .patch("/recipes/{id}", recipeId)
        .then()
        .statusCode(415)
        .contentType(startsWith("application/problem+json"))
        .body("code", equalTo("unsupported-media-type"));
    assertEquals(before, given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then().statusCode(200).extract().jsonPath().getMap("$"));

    given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body("{\"name\":\"Updated\"}")
        .put("/recipes/{id}", recipeId)
        .then()
        .statusCode(405)
        .header("Allow", equalTo("GET, PATCH, DELETE"))
        .contentType(startsWith("application/problem+json"))
        .body("code", equalTo("method-not-allowed"));
    assertEquals(before, given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then().statusCode(200).extract().jsonPath().getMap("$"));
  }

  @Test
  void trimsRecipeNameAndPreservesTimestampsAcrossReadsAndNoOpPatches() {
    String recipeId = given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body("{\"name\":\"  A\\u0308pfel ÖL Straße  \"}")
        .post("/recipes")
        .then()
        .statusCode(201)
        .extract().path("id");
    var initial = given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .body("name", equalTo("A\u0308pfel ÖL Straße"))
        .extract()
        .response();

    given().header("Connection", "close")
        .get("/recipes")
        .then()
        .statusCode(200)
        .body("", hasSize(1));

    given().header("Connection", "close")
        .contentType(MERGE_PATCH + "; charset=UTF-8")
        .body("{\"name\":\"  A\\u0308pfel ÖL Straße  \"}")
        .patch("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .body("createdAt", equalTo(initial.path("createdAt")))
        .body("updatedAt", equalTo(initial.path("updatedAt")));

    given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .body("updatedAt", equalTo(initial.path("updatedAt")));
  }

  @Test
  void normalizesIngredientStringsOnCreateAndPatch() {
    String id = createRecipe("""
        {
          "name": "  Soup  ",
          "method": "  First line\\n    Second line  ",
          "ingredients": [
            {"name": "  Rice  ", "amount": "  2  ", "unit": "  cups  "},
            {"name": "  Salt  ", "amount": "  ", "unit": null, "optional": false},
            {"name": "Water"}
          ]
        }
        """);
    var before = given().header("Connection", "close")
        .get("/recipes/{id}", id)
        .then().statusCode(200)
        .body("name", equalTo("Soup"))
        .body("method", equalTo("  First line\n    Second line  "))
        .body("ingredients[0].name", equalTo("Rice"))
        .body("ingredients[0].amount", equalTo("2"))
        .body("ingredients[0].unit", equalTo("cups"))
        .body("ingredients[1].name", equalTo("Salt"))
        .body("ingredients[1].amount", equalTo(""))
        .body("ingredients[1].unit", org.hamcrest.Matchers.nullValue())
        .body("ingredients[1].optional", equalTo(false))
        .body("ingredients[2]", not(hasKey("amount")))
        .body("ingredients[2]", not(hasKey("unit")))
        .extract().jsonPath().getMap("$");

    given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("""
            {
              "ingredients": [
                {"name": " Rice ", "amount": " 2 ", "unit": " cups "},
                {"name": " Salt ", "amount": " ", "unit": null, "optional": false},
                {"name": " Water "}
              ]
            }
            """)
        .patch("/recipes/{id}", id)
        .then().statusCode(200)
        .body("updatedAt", equalTo(before.get("updatedAt")));
    assertEquals(before, given().header("Connection", "close")
        .get("/recipes/{id}", id)
        .then().statusCode(200).extract().jsonPath().getMap("$"));

    given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("""
            {"ingredients":[{"name":"  Milk  ","amount":null,"unit":"  ml  "}]}
            """)
        .patch("/recipes/{id}", id)
        .then().statusCode(200)
        .body("name", equalTo("Soup"))
        .body("method", equalTo("  First line\n    Second line  "))
        .body("createdAt", equalTo(before.get("createdAt")))
        .body("ingredients", hasSize(1))
        .body("ingredients[0].name", equalTo("Milk"))
        .body("ingredients[0].amount", org.hamcrest.Matchers.nullValue())
        .body("ingredients[0].unit", equalTo("ml"))
        .body("ingredients[0]", not(hasKey("optional")));
  }

  @Test
  void rejectsMultipleInvalidIngredientNamesOnCreateAndPatchWithoutWriting() {
    String invalidIngredients = """
        [
          {"name": ""},
          {"name": "   "},
          {"name": null},
          {},
          {"name": 42},
          {"name": "Valid", "amount": 1, "unit": true}
        ]
        """;
    assertValidationErrors(given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body("{\"name\":\"Invalid\",\"ingredients\":" + invalidIngredients + "}")
        .post("/recipes")
        .then().body("errors", hasSize(7)),
        "/ingredients/0/name", "/ingredients/1/name", "/ingredients/2/name",
        "/ingredients/3/name", "/ingredients/4/name", "/ingredients/5/amount",
        "/ingredients/5/unit");
    given().header("Connection", "close")
        .get("/recipes")
        .then().statusCode(200).body("", hasSize(0));

    String id = createRecipe("""
        {"name":"Original","method":"Keep","ingredients":[{"name":"Rice"}]}
        """);
    var before = given().header("Connection", "close")
        .get("/recipes/{id}", id)
        .then().statusCode(200).extract().jsonPath().getMap("$");
    assertValidationErrors(given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{\"method\":\"Changed\",\"ingredients\":" + invalidIngredients + "}")
        .patch("/recipes/{id}", id)
        .then().body("errors", hasSize(7)),
        "/ingredients/0/name", "/ingredients/1/name", "/ingredients/2/name",
        "/ingredients/3/name", "/ingredients/4/name", "/ingredients/5/amount",
        "/ingredients/5/unit");
    assertEquals(before, given().header("Connection", "close")
        .get("/recipes/{id}", id)
        .then().statusCode(200).extract().jsonPath().getMap("$"));
  }

  @Test
  void appliesMergePatchAndValidatesPatchRequests() {
    String recipeId = createRecipe("""
        {
          "name": "Rice Pudding",
          "method": "Cook",
          "ingredients": [{"name": "Rice", "amount": "2"}]
        }
        """);

    var before = given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .extract()
        .jsonPath()
        .getMap("$");

    assertValidationErrors(given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("""
            {
              "id": null,
              "unknown": null
            }
            """)
        .patch("/recipes/{id}", recipeId)
        .then()
        .body("errors", hasSize(2)), "/id", "/unknown");
    assertEquals(before, given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .extract()
        .jsonPath()
        .getMap("$"));

    assertValidationErrors(given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{\"name\":\"\"}")
        .patch("/recipes/{id}", recipeId)
        .then(), "/name");
    assertEquals(before, given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .extract()
        .jsonPath()
        .getMap("$"));

    assertValidationErrors(given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{\"name\":null,\"method\":\"changed\"}")
        .patch("/recipes/{id}", recipeId)
        .then(), "/name");
    assertEquals(before, given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .extract()
        .jsonPath()
        .getMap("$"));

    given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{\"method\":null,\"ingredients\":[{\"name\":\"Milk\"}]}")
        .patch("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .body("name", equalTo("Rice Pudding"))
        .body("$", not(hasKey("method")))
        .body("ingredients", hasSize(1))
        .body("ingredients[0].name", equalTo("Milk"))
        .body("ingredients[0]", not(hasKey("amount")));
  }

  @Test
  void validatesIngredientShapesAndAllowsNullableValues() {
    assertValidationErrors(given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body("""
            {"name":"Invalid", "method":42, "ingredients":[{}, {"name":7,"optional":"yes"}]}
            """)
        .post("/recipes")
        .then(), "/method", "/ingredients/0/name", "/ingredients/1/name",
        "/ingredients/1/optional");

    assertValidationErrors(given().header("Connection", "close")
        .contentType(ContentType.JSON)
        .body("""
            {"name":"Invalid", "ingredients":[{"name":"Rice","extra/key~":null}]}
            """)
        .post("/recipes")
        .then(), "/ingredients/0/extra~1key~0");

    for (String invalidIngredients : new String[]{"{}", "[42]", "[null]"}) {
      assertValidationErrors(given().header("Connection", "close")
          .contentType(ContentType.JSON)
          .body("{\"name\":\"Invalid\",\"ingredients\":" + invalidIngredients + "}")
          .post("/recipes")
          .then(), invalidIngredients.equals("{}") ? "/ingredients" : "/ingredients/0");
    }

    String id = createRecipe("""
        {"name":"  Valid  ","method":null,
         "ingredients":[{"name":"Rice","amount":null,"unit":null,"optional":null},
                        {"name":"  untrimmed  ","amount":"","unit":"","optional":false}]}
        """);
    given().header("Connection", "close")
        .get("/recipes/{id}", id)
        .then()
        .statusCode(200)
        .body("name", equalTo("Valid"))
        .body("ingredients[0].name", equalTo("Rice"))
        .body("ingredients[0].amount", org.hamcrest.Matchers.nullValue())
        .body("ingredients[0].unit", org.hamcrest.Matchers.nullValue())
        .body("ingredients[0].optional", org.hamcrest.Matchers.nullValue())
        .body("ingredients[1].name", equalTo("untrimmed"))
        .body("ingredients[1].amount", equalTo(""))
        .body("ingredients[1].unit", equalTo(""))
        .body("ingredients[1].optional", equalTo(false));

    given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{\"ingredients\":null}")
        .patch("/recipes/{id}", id)
        .then()
        .statusCode(200)
        .body("name", equalTo("Valid"))
        .body("$", not(hasKey("ingredients")));
    createRecipe("{\"name\":\"Nullable ingredients\",\"ingredients\":null}");
  }

  @Test
  void createsReadsAndUpdatesARecipe() {
    String recipeId = createRecipe("""
        {
          "name": "Rice Pudding",
          "method": "Original method",
          "ingredients": [{"name": "Rice", "amount": "2"}]
        }
        """);

    var initial = given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .body("createdAt", matchesPattern(RFC3339_MICROSECONDS))
        .body("updatedAt", matchesPattern(RFC3339_MICROSECONDS))
        .extract()
        .response();

    given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("{}")
        .patch("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .body("createdAt", equalTo(initial.path("createdAt")))
        .body("updatedAt", equalTo(initial.path("updatedAt")));

    given().header("Connection", "close")
        .get("/recipes")
        .then()
        .statusCode(200)
        .body("", hasSize(1))
        .body("name", hasItem("Rice Pudding"));

    given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .body("id", equalTo(recipeId))
        .body("name", equalTo("Rice Pudding"))
        .body("createdAt", equalTo(initial.path("createdAt")))
        .body("updatedAt", equalTo(initial.path("updatedAt")))
        .body("method", equalTo("Original method"));

    var changed = given().header("Connection", "close")
        .contentType(MERGE_PATCH)
        .body("""
            {
              "name": "Rice Pudding with Cinnamon",
              "method": null,
              "ingredients": [
                {"name": "Rice"},
                {"name": "Cinnamon", "amount": "a pinch"}
              ]
            }
            """)
        .patch("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .body("name", equalTo("Rice Pudding with Cinnamon"))
        .body("createdAt", equalTo(initial.path("createdAt")))
        .body("updatedAt", matchesPattern(RFC3339_MICROSECONDS))
        .body("$", not(hasKey("method")))
        .body("ingredients", hasSize(2))
        .body("ingredients[0].name", equalTo("Rice"))
        .body("ingredients[0]", not(hasKey("amount")))
        .body("ingredients[1].amount", equalTo("a pinch"))
        .extract()
        .response();
    assertNotEquals(initial.jsonPath()
        .getString("updatedAt"),
        changed.jsonPath()
            .getString("updatedAt"));

    given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(200)
        .body("name", equalTo("Rice Pudding with Cinnamon"))
        .body("$", not(hasKey("method")))
        .body("createdAt", equalTo(initial.path("createdAt")))
        .body("updatedAt", equalTo(changed.path("updatedAt")))
        .body("ingredients", hasSize(2));

    var listed = given().header("Connection", "close")
        .get("/recipes")
        .then()
        .statusCode(200)
        .body("", hasSize(1))
        .extract()
        .response();
    assertEquals(changed.jsonPath()
        .getMap("$"),
        listed.jsonPath()
            .getMap("[0]"));
  }

  @Test
  void deletesARecipe() {
    String recipeId = createRecipe("{\"name\":\"Rice Pudding\"}");

    given().header("Connection", "close")
        .delete("/recipes/{id}", recipeId)
        .then()
        .statusCode(204);

    given().header("Connection", "close")
        .get("/recipes/{id}", recipeId)
        .then()
        .statusCode(404)
        .contentType(startsWith("application/problem+json"))
        .body("code", equalTo("recipe-not-found"));

    given().header("Connection", "close")
        .get("/recipes")
        .then()
        .statusCode(200)
        .body("", hasSize(0));

    given().header("Connection", "close")
        .delete("/recipes/{id}", "unknown")
        .then()
        .statusCode(404)
        .body("code", equalTo("recipe-not-found"));
  }

}
