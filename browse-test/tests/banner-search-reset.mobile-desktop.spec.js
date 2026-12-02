import { expect, test } from "./graphql-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";
import { controls, identity } from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

test("banner resets search without losing the header or form", async ({
  page,
  graphqlMocks,
}) => {
  const sortBy = "rating_average:desc,rating_count:desc,recipe_id_sort:asc";
  await graphqlMocks.add([
    browseServices(),
    searchResults("banner-reset", 1, 0, [], sortBy),
    controls("owner"),
    identity("owner"),
  ]);
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
  await page.goto(`/?q=banner-reset&sort_by=${encodeURIComponent(sortBy)}`);
  const banner = page.locator("header-component a[href='/']");
  const search = page.getByRole("searchbox", { name: "Rezepte suchen" });
  const sort = page.getByLabel("Sortieren nach", { exact: true });
  await expect(banner).toBeVisible();
  await expect(search).toHaveValue("banner-reset");
  await expect(sort).toHaveValue(sortBy);
  await graphqlMocks.add([
    browseServices(),
    searchResults("*", 1, 0, []),
    controls("owner"),
    identity("owner"),
  ]);
  const response = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === "/" &&
      response.request().headers()["hx-boosted"] === "true",
  );
  await banner.click();
  expect((await response).ok()).toBeTruthy();
  await expect(page).toHaveURL("/");
  await expect(banner).toBeVisible();
  await expect(
    page.getByRole("heading", { name: "Alle Rezepte" }),
  ).toBeVisible();
  await expect(search).toHaveValue("");
  await expect(sort).toHaveValue("");
  await expect(page.locator("#browse-results")).toBeVisible();
});
