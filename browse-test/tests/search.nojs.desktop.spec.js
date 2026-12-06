import { expect, test } from "./graphql-mocks.js";

test.use({ javaScriptEnabled: false });

test("ordinary GET search works without JavaScript", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add([
    {
      operationName: "BrowseServices",
      variables: {},
      response: { data: { searchOnline: true, ratingsOnline: false } },
    },
    {
      operationName: "BrowseServices",
      variables: {},
      response: { data: { searchOnline: true, ratingsOnline: false } },
    },
    {
      operationName: "BrowseSearch",
      variables: { options: { q: "*", page: 1, per_page: 24 } },
      response: {
        data: {
          searchRecipes: { hits: [], found: 0, page: 1, perPage: 24 },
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
            hits: [
              {
                id: "mock-search-recipe",
                name: "Mock recipe",
                tags: [],
                thumbnailUrl: null,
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
  await page.goto("/");
  await page
    .getByRole("searchbox", { name: "Rezepte suchen" })
    .fill("Mock recipe");
  await page
    .getByLabel("Sortieren nach", { exact: true })
    .selectOption("name_sort:asc,recipe_id_sort:asc");
  await page.getByRole("searchbox", { name: "Rezepte suchen" }).press("Enter");
  await expect(page).toHaveURL(/q=Mock\+recipe/);
  await expect(
    page.getByRole("link", { name: "Rezept Mock recipe", exact: true }),
  ).toBeVisible();
  expect(new URL(page.url()).searchParams.get("sort_by")).toBe(
    "name_sort:asc,recipe_id_sort:asc",
  );
});
