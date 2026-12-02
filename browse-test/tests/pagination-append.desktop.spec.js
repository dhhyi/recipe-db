import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";
import { controls, identity } from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

test("HTMX inserts the next server page without replacing earlier tiles", async ({
  page,
  graphqlMocks,
}) => {
  const query = "E2E Suchrezept";
  const sortBy = "created_at:desc,recipe_id_sort:asc";
  const ids = Array.from({ length: 25 }, (_, index) => `append-${index}`);
  const firstPage = searchResults(query, 1, 25, ids.slice(0, 24), sortBy);
  const nextPage = searchResults(query, 2, 25, ids.slice(24), sortBy);
  await graphqlMocks.add([
    browseServices(),
    firstPage,
    controls("owner"),
    identity("owner"),
    browseServices(),
    nextPage,
    browseServices(),
    firstPage,
    nextPage,
    controls("owner"),
    identity("owner"),
  ]);
  await manualSentinel(page);
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
  await page.goto(
    `/?q=${encodeURIComponent(query)}&sort_by=${encodeURIComponent(sortBy)}`,
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(24);
  const pagination = page.getByRole("navigation", {
    name: "Weitere Rezepte",
  });
  await expect(pagination).toHaveCSS("grid-column", "1 / -1");
  await expect(pagination).toHaveCSS("order", "1");
  const first = page.locator("[data-recipe-id]").first();
  const firstID = await first.getAttribute("data-recipe-id");
  await first.evaluate((card) => {
    card.dataset.originalNode = "true";
  });
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await page.evaluate(() => window.triggerBrowseSentinel());
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-page",
    "2",
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  await expect(page.getByRole("status")).toHaveText(
    "25 Rezepte gefunden. Alle Rezepte geladen.",
  );
  await expect(page.locator(`[data-recipe-id="${firstID}"]`)).toHaveAttribute(
    "data-original-node",
    "true",
  );
  await expect(page.locator("[data-add-recipe]")).toHaveCount(1);
  await expect(page.getByRole("link", { name: "Mehr laden" })).toHaveCount(0);
  expect(new URL(page.url()).searchParams.get("sort_by")).toBe(sortBy);
  expect(new URL(page.url()).searchParams.has("seen")).toBe(false);
  await page.reload();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-page",
    "2",
  );
});
