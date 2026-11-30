import { expect, test } from "./graphql-mocks.js";

function browseIdentity() {
  return {
    operationName: "BrowseIdentity",
    variables: {},
    response: {
      data: {
        maintenance: false,
        myCapabilities: { role: "anonymous" },
        myEmail: null,
      },
    },
  };
}

function recipeById(id, name = "Mock recipe") {
  return {
    operationName: "RecipeById",
    variables: { id },
    response: {
      data: {
        recipe: {
          id,
          name,
          updatedAt: "2026-01-01T00:00:00Z",
          method: "Mock method",
          tags: [],
          image: null,
          images: [],
          ingredients: [],
          rating: { recipeId: id, average: 0, count: 0 },
        },
      },
    },
  };
}

function similarCard(id, name = `Mock similar ${id}`) {
  return {
    operationName: "SimilarRecipeCard",
    variables: { id },
    response: {
      data: {
        recipe: {
          id,
          name,
          tags: [],
          image: null,
          rating: { recipeId: id, average: 0, count: 0 },
        },
      },
    },
  };
}

function recipeControls() {
  return {
    operationName: "RecipeControls",
    variables: {},
    response: {
      data: {
        maintenance: false,
        myCapabilities: {
          role: "anonymous",
          canManageRecipes: false,
          canManageImages: false,
        },
        recipeEditOnline: false,
        imagesOnline: false,
        imageEditOnline: false,
      },
    },
  };
}

test("lazy similarity loads and appends cards only on explicit actions", async ({
  page,
  graphqlMocks,
}) => {
  const sourceId = "similar-source";
  const ids = ["similar-01", "similar-02", "similar-03", "similar-04"];
  await graphqlMocks.add([
    browseIdentity(),
    recipeControls(),
    recipeById(sourceId, "Mock similar source"),
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: sourceId },
      response: { data: { similarRecipeIds: ids } },
    },
    ...ids.map((id) => similarCard(id)),
  ]);

  let initialRequests = 0;
  page.on("request", (request) => {
    if (new URL(request.url()).pathname === `/recipe/${sourceId}/similar`) {
      initialRequests += 1;
    }
  });
  await page.goto(`/recipe/${sourceId}`);
  await expect(page.locator("#similar-recipes")).toBeVisible();
  expect(initialRequests).toBe(0);
  await page.evaluate(() =>
    window.scrollTo(0, document.documentElement.scrollHeight),
  );
  await expect.poll(() => initialRequests).toBe(1);
  await expect(
    page.locator("recipe-tile-component[data-recipe-id]"),
  ).toHaveCount(3);

  const button = page
    .locator("#similar-recipes")
    .getByRole("button", { name: "Mehr anzeigen" });
  await button.click();
  await expect(
    page.locator("recipe-tile-component[data-recipe-id]"),
  ).toHaveCount(4);
  await expect(page).toHaveURL(`/recipe/${sourceId}`);
});

test("failed append retains cards and permits retry", async ({
  page,
  graphqlMocks,
}) => {
  const sourceId = "similar-retry-source";
  const ids = ["retry-01", "retry-02", "retry-03", "retry-04"];
  await graphqlMocks.add([
    browseIdentity(),
    recipeControls(),
    recipeById(sourceId),
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: sourceId },
      response: { data: { similarRecipeIds: ids } },
    },
    ...ids.map((id) => similarCard(id)),
  ]);

  await page.goto(`/recipe/${sourceId}`);
  await page.evaluate(() =>
    window.scrollTo(0, document.documentElement.scrollHeight),
  );
  await expect(
    page.locator("recipe-tile-component[data-recipe-id]"),
  ).toHaveCount(3);

  const failureHandler = (route) =>
    route.fulfill({ status: 500, body: "Service unavailable" });
  await page.route(`**/recipe/${sourceId}/similar/more`, failureHandler);
  const button = page
    .locator("#similar-recipes")
    .getByRole("button", { name: "Mehr anzeigen" });
  await button.click();
  await expect(
    page.getByText("Ähnliche Rezepte konnten nicht geladen werden", {
      exact: false,
    }),
  ).toBeVisible();
  await expect(
    page.locator("recipe-tile-component[data-recipe-id]"),
  ).toHaveCount(3);
  await expect(
    page.locator("#similar-recipes input[name='remainingId']"),
  ).toHaveCount(1);

  await page.unroute(`**/recipe/${sourceId}/similar/more`, failureHandler);
  await page
    .locator("#similar-recipes")
    .getByRole("button", { name: "Erneut versuchen" })
    .click();
  await expect(
    page.locator("recipe-tile-component[data-recipe-id]"),
  ).toHaveCount(4);
});

test("initial lazy failure offers explicit retry", async ({
  page,
  graphqlMocks,
}) => {
  const sourceId = "similar-initial-retry";
  await graphqlMocks.add([
    browseIdentity(),
    recipeControls(),
    recipeById(sourceId),
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: sourceId },
      response: { data: { similarRecipeIds: ["similar-retry-card"] } },
    },
    similarCard("similar-retry-card"),
  ]);

  let fail = true;
  await page.route(`**/recipe/${sourceId}/similar`, (route) =>
    fail ? route.abort("failed") : route.fallback(),
  );
  await page.goto(`/recipe/${sourceId}`);
  await page.evaluate(() =>
    window.scrollTo(0, document.documentElement.scrollHeight),
  );
  await expect(
    page.getByText("Ähnliche Rezepte konnten nicht geladen werden", {
      exact: false,
    }),
  ).toBeVisible();
  fail = false;
  await page
    .locator("#similar-recipes")
    .getByRole("button", { name: /erneut|wiederholen/i })
    .click();
  await expect(
    page.locator("recipe-tile-component[data-recipe-id]"),
  ).toHaveCount(1);
});

test("empty similarity hides the section", async ({ page, graphqlMocks }) => {
  const sourceId = "similar-empty-source";
  await graphqlMocks.add([
    browseIdentity(),
    recipeControls(),
    recipeById(sourceId),
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: sourceId },
      response: { data: { similarRecipeIds: [] } },
    },
  ]);

  await page.goto(`/recipe/${sourceId}`);
  await page.evaluate(() =>
    window.scrollTo(0, document.documentElement.scrollHeight),
  );
  await expect(page.locator("#similar-recipes")).toBeHidden();
});
