import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import {
  browseServices,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";

test.use({ reducedMotion: "reduce" });

test("custom native sort survives pagination, reload, history, and text edits", async ({
  page,
  graphqlMocks,
}) => {
  const query = "E2E Suchrezept";
  const sortBy = "rating_average:desc,_text_match:desc,recipe_id_sort:asc";
  const ids = Array.from({ length: 25 }, () => randomUUID());
  const id = ids[0];
  const firstPage = searchResults(query, 1, 25, ids.slice(0, 24), sortBy);
  const nextPage = searchResults(query, 2, 25, ids.slice(24), sortBy);
  const restoredBrowse = [
    browseServices(),
    firstPage,
    nextPage,
    controls("owner"),
    identity("owner"),
  ];
  const fragments = detailFragments(id);
  fragments[0].response.data.myCapabilities = {
    role: "owner",
    canManageRecipes: true,
  };
  fragments[1] = controls("owner", true);
  fragments[2].response.data.myCapabilities = { role: "owner", canRate: true };
  const detail = [
    identity("owner"),
    ...fragments,
    {
      operationName: "RecipeRating",
      variables: { id },
      response: {
        data: {
          myCapabilities: { role: "owner", canRate: true },
          recipe: {
            id,
            rating: { recipeId: id, average: 0, count: 0, myRating: null },
          },
        },
      },
    },
    ...detailLazy(id),
  ];
  await graphqlMocks.add([
    browseServices(),
    firstPage,
    controls("owner"),
    identity("owner"),
    browseServices(),
    nextPage,
    ...restoredBrowse,
    recipeById(id, []),
    ...detail,
    ...restoredBrowse,
    recipeById(id, []),
    ...detail,
    ...restoredBrowse,
    browseServices(),
    searchResults("custom sort query", 1, 0, [], sortBy),
    browseServices(),
    searchResults("custom sort query", 1, 0, [], sortBy),
    controls("owner"),
    identity("owner"),
    browseServices(),
    searchResults("custom sort query", 1, 0, []),
  ]);
  await manualSentinel(page);
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
  const url = new URL("/", process.env.BASE_URL || "http://traefik");
  url.searchParams.set("q", query);
  url.searchParams.set("sort_by", sortBy);
  await page.goto(url.pathname + url.search);

  const sort = page.getByLabel("Sortieren nach", { exact: true });
  const search = page.getByRole("searchbox", { name: "Rezepte suchen" });
  await expect(sort).toHaveValue(sortBy);
  await expect(sort.locator("option:checked")).toHaveText(
    "Benutzerdefinierte Sortierung",
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(24);
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await page.evaluate(() => window.triggerBrowseSentinel());
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  expect(new URL(page.url()).searchParams.get("sort_by")).toBe(sortBy);
  await page.reload();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  await expect(sort).toHaveValue(sortBy);

  const detailResponses = () =>
    Promise.all(
      ["inspirations", "similar"].map((suffix) =>
        page.waitForResponse(
          (response) =>
            new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
        ),
      ),
    );
  const detailLoaded = detailResponses();
  await page.locator("[data-recipe-id] a[slot=title]").first().click();
  await expect(page).toHaveURL(`/recipe/${id}`);
  await expect(
    page.getByRole("heading", { name: `Mock ${id}`, exact: true }),
  ).toBeVisible();
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await page.evaluate(() => window.triggerBrowseSentinel());
  for (const response of await detailLoaded) expect(response.ok()).toBeTruthy();
  await page.goBack();
  await expect(page).toHaveURL(/sort_by=/);
  expect(new URL(page.url()).searchParams.get("sort_by")).toBe(sortBy);
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  await expect(sort).toHaveValue(sortBy);
  const forwardLoaded = detailResponses();
  await page.goForward();
  await expect(page).toHaveURL(`/recipe/${id}`);
  await expect(
    page.getByRole("heading", { name: `Mock ${id}`, exact: true }),
  ).toBeVisible();
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await page.evaluate(() => window.triggerBrowseSentinel());
  for (const response of await forwardLoaded)
    expect(response.ok()).toBeTruthy();
  await page.goBack();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  await expect(sort).toHaveValue(sortBy);

  await search.fill("custom sort query");
  await expect(page).toHaveURL(/q=custom\+sort\+query/);
  expect(new URL(page.url()).searchParams.get("sort_by")).toBe(sortBy);
  await expect(sort).toHaveValue(sortBy);
  await page.reload();
  await expect(search).toHaveValue("custom sort query");
  await expect(sort).toHaveValue(sortBy);
  await expect(sort.locator("option:checked")).toHaveText(
    "Benutzerdefinierte Sortierung",
  );
  await sort.selectOption("");
  await expect
    .poll(() => new URL(page.url()).searchParams.has("sort_by"))
    .toBe(false);
  expect(new URL(page.url()).searchParams.has("sort_by")).toBe(false);
  await expect(sort.locator("option:checked")).toHaveText("Automatisch");
});
