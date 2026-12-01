import { expect, test } from "./graphql-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";
import { controls, identity } from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

test("scrolling into the loading placeholder requests the next page", async ({
  page,
  graphqlMocks,
}) => {
  const query = "E2E Suchrezept";
  const ids = Array.from({ length: 25 }, (_, index) => `scroll-${index}`);
  await graphqlMocks.add([
    browseServices(),
    searchResults(query, 1, 25, ids.slice(0, 24)),
    controls("owner"),
    identity("owner"),
    browseServices(),
    searchResults(query, 2, 25, ids.slice(24)),
  ]);
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
  await page.goto(`/?q=${encodeURIComponent(query)}`);
  await expect(page.locator("[data-recipe-id]")).toHaveCount(24);
  await page.locator("#browse-pagination nav").scrollIntoViewIfNeeded();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-page",
    "2",
  );
});
