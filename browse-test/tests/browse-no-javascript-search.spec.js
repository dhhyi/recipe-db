import { expect, test } from "./graphql-mocks.js";

test("ordinary GET search works without JavaScript", async ({
  browser,
  baseURL,
  graphqlMocks,
}) => {
  await graphqlMocks.add([
    {
      operationName: "BrowseServices",
      variables: {},
      response: { data: { searchOnline: true, ratingsOnline: false } },
    },
    {
      operationName: "BrowseIdentity",
      variables: {},
      response: {
        data: {
          maintenance: false,
          myCapabilities: { role: "anonymous" },
          myEmail: null,
        },
      },
    },
    {
      operationName: "BrowseControls",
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
        },
      },
    },
    {
      operationName: "BrowseSearch",
      variables: { options: { q: "*", page: 1, per_page: 24 } },
      response: {
        data: {
          searchRecipes: { recipes: [], found: 0, page: 1, perPage: 24 },
        },
      },
    },
    {
      operationName: "BrowseSearch",
      variables: {
        options: {
          q: "Mock recipe",
          page: 1,
          per_page: 24,
          sort_by: "name_sort:asc,recipe_id_sort:asc",
        },
      },
      response: {
        data: {
          searchRecipes: {
            recipes: [
              {
                id: "mock-search-recipe",
                name: "Mock recipe",
                tags: [],
                image: null,
                rating: {
                  recipeId: "mock-search-recipe",
                  average: 0,
                  count: 0,
                },
              },
            ],
            found: 1,
            page: 1,
            perPage: 24,
          },
        },
      },
    },
  ]);
  const context = await browser.newContext({
    javaScriptEnabled: false,
    baseURL,
  });
  try {
    const page = await context.newPage();
    await page.goto("/");
    await page
      .getByRole("searchbox", { name: "Rezepte suchen" })
      .fill("Mock recipe");
    await page
      .getByLabel("Sortieren nach", { exact: true })
      .selectOption("name_sort:asc,recipe_id_sort:asc");
    await page
      .getByRole("searchbox", { name: "Rezepte suchen" })
      .press("Enter");
    await expect(page).toHaveURL(/q=Mock\+recipe/);
    await expect(
      page.getByRole("link", { name: "Rezept Mock recipe", exact: true }),
    ).toBeVisible();
    expect(new URL(page.url()).searchParams.get("sort_by")).toBe(
      "name_sort:asc,recipe_id_sort:asc",
    );
  } finally {
    await context.close();
  }
});
