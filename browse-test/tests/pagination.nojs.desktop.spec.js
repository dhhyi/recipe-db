import { expect, test } from "./graphql-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";

test.use({ javaScriptEnabled: false });

test("a loading placeholder does not add a no-JavaScript pagination link", async ({
  page,
  graphqlMocks,
}) => {
  const query = "E2E Suchrezept";
  const sortBy = "created_at:desc,recipe_id_sort:asc";
  const ids = Array.from({ length: 24 }, (_, index) => `nojs-${index}`);
  await graphqlMocks.add([
    browseServices(),
    searchResults(query, 1, 25, ids, sortBy),
  ]);
  await page.goto(
    `/?q=${encodeURIComponent(query)}&sort_by=${encodeURIComponent(sortBy)}`,
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(24);
  await expect(
    page.locator("#browse-pagination [aria-busy='true']"),
  ).toHaveAttribute("aria-label", "Weitere Rezepte werden geladen");
  await expect(page.getByRole("link", { name: "Mehr laden" })).toHaveCount(0);
});
