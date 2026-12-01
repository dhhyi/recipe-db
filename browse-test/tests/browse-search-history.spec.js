import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";

test("a failed history cache miss renders a truthful error page", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  await graphqlMocks.add([
    browseServices(),
    searchResults("boundary", 1, 2, [id, "stale-snapshot"]),
    controls("owner"),
    identity("owner"),
    identity("owner"),
    recipeById(id, []),
    ...detailFragments(id),
    ...detailLazy(id),
  ]);
  await page.goto("/?q=boundary");
  await expect(page.locator("[data-recipe-id]")).toHaveCount(2);
  await page.evaluate(() => {
    window.htmx.config.historyCacheSize = 0;
  });
  const lazyResponses = ["inspirations", "similar"].map((suffix) =>
    page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
    ),
  );
  await page.locator(`[data-recipe-id="${id}"] a[slot=title]`).click();
  await expect(page).toHaveURL(`/recipe/${id}`);
  await expect(
    page.getByRole("heading", { name: `Mock ${id}`, exact: true }),
  ).toBeVisible();
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  for (const response of await Promise.all(lazyResponses)) {
    expect(response.ok()).toBeTruthy();
  }
  await graphqlMocks.add([
    browseServices(),
    {
      operationName: "BrowseSearch",
      variables: { options: { q: "boundary", page: 1, per_page: 24 } },
      response: { data: null, errors: [{ message: "search unavailable" }] },
    },
    controls("owner"),
    identity("owner"),
  ]);
  const restoration = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === "/" &&
      response.request().headers()["hx-history-restore-request"] === "true",
  );
  await page.goBack();
  expect((await restoration).status()).toBe(200);
  await expect(
    page.getByText("Rezepte konnten nicht geladen werden.", { exact: true }),
  ).toBeVisible();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(0);
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-kind",
    "error",
  );
  await expect(page.locator("[data-add-recipe]")).toHaveCount(1);
  await expect(page).toHaveTitle(
    "Rezepte konnten nicht geladen werden | RezeptDB",
  );
});
