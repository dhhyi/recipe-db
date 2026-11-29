import { test, expect } from "./graphql-mocks.js";

test("opens Browse", async ({ page, graphqlMocks }) => {
  await graphqlMocks.add([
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
          searchRecipes: { recipes: [], found: 0, page: 1, perPage: 24 },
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
  ]);
  const response = await page.goto("/");
  expect(response).not.toBeNull();
  expect(response.ok()).toBe(true);
  await expect(
    page.getByRole("heading", { name: "Alle Rezepte", exact: true }),
  ).toBeVisible();
});
