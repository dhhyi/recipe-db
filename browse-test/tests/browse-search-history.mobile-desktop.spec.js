import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import {
  initialBrowse,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";

function recipeWithImage(id) {
  const result = recipeById(id, []);
  const url =
    "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='10' height='10'%3E%3C/svg%3E";
  result.response.data.recipe.image = { url, thumbUrl: url };
  result.response.data.recipe.images = [{ id: `${id}-image`, url }];
  return result;
}

test.describe("history cache miss", () => {
  test("Back reconstructs loaded depth and controls without transitions", async ({
    page,
    graphqlMocks,
  }) => {
    const id = randomUUID();
    const ids = Array.from({ length: 72 }, (_, index) =>
      index === 0 ? id : `history-${index}`,
    );
    const results = [1, 2, 3].map((number) =>
      searchResults(
        "boundary",
        number,
        72,
        ids.slice((number - 1) * 24, number * 24),
      ),
    );
    const restoredBrowse = [...results, controls("owner"), identity("owner")];
    await manualSentinel(page);
    await page.addInitScript(() => {
      window.historyEvents = [];
      window.transitionCount = 0;
      for (const name of [
        "htmx:historyCacheHit",
        "htmx:historyCacheMissLoad",
      ]) {
        document.addEventListener(name, () => window.historyEvents.push(name));
      }
      const start = document.startViewTransition.bind(document);
      document.startViewTransition = (...args) => {
        window.transitionCount++;
        return start(...args);
      };
    });
    await graphqlMocks.add([
      ...initialBrowse(),
      ...results,
      identity("owner"),
      recipeWithImage(id),
      ...detailFragments(id),
      ...detailLazy(id),
      ...restoredBrowse,
      identity("owner"),
      recipeWithImage(id),
      ...detailFragments(id),
      ...detailLazy(id),
      ...restoredBrowse,
      ...restoredBrowse,
    ]);
    await page.goto("/");
    const search = page.getByRole("searchbox");
    await search.fill("boundary");
    await search.press("Enter");
    await expect(page.locator("[data-recipe-id]")).toHaveCount(24);
    for (const count of [48, 72]) {
      await expect(page.locator(".htmx-settling")).toHaveCount(0);
      await page.evaluate(() => window.triggerBrowseSentinel());
      await expect(page.locator("[data-recipe-id]")).toHaveCount(count);
    }
    await page.evaluate(() => {
      window.htmx.config.historyCacheSize = 0;
      window.scrollTo(0, 700);
    });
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
    await page.locator(`[data-recipe-id="${id}"] a[slot=title]`).click();
    await expect(page).toHaveURL(`/recipe/${id}`);
    await expect(
      page.getByRole("heading", { name: `Mock ${id}`, exact: true }),
    ).toBeVisible();
    await expect(page.locator(".recipe-image")).toBeVisible();
    await expect(page.locator(".htmx-settling")).toHaveCount(0);
    await page.evaluate(() => window.triggerBrowseSentinel());
    for (const response of await detailLoaded)
      expect(response.ok()).toBeTruthy();
    await page.evaluate(() => {
      window.historyEvents = [];
      window.transitionCount = 0;
    });
    await page.goBack();
    await expect(search).toHaveValue("boundary");
    await expect(page.locator("[data-recipe-id]")).toHaveCount(72);
    await expect(page.locator("#browse-metadata")).toHaveAttribute(
      "data-page",
      "3",
    );
    await expect(search).toBeVisible();
    await expect(page.locator("[data-add-recipe]")).toHaveCount(1);
    expect(await page.evaluate(() => window.transitionCount)).toBe(0);
    expect(await page.evaluate(() => window.historyEvents)).toEqual([
      "htmx:historyCacheMissLoad",
    ]);
    const forwardLoaded = detailResponses();
    await page.goForward();
    await expect(page).toHaveURL(`/recipe/${id}`);
    await expect(
      page.getByRole("heading", { name: `Mock ${id}`, exact: true }),
    ).toBeVisible();
    await expect(page.locator(".recipe-image")).toBeVisible();
    await expect(page.locator(".htmx-settling")).toHaveCount(0);
    await page.evaluate(() => window.triggerBrowseSentinel());
    for (const response of await forwardLoaded)
      expect(response.ok()).toBeTruthy();
    expect(await page.evaluate(() => window.transitionCount)).toBe(0);
    expect(await page.evaluate(() => window.historyEvents)).toEqual([
      "htmx:historyCacheMissLoad",
      "htmx:historyCacheMissLoad",
    ]);
    await page.goBack();
    await expect(search).toHaveValue("boundary");
    await expect(page.locator("[data-recipe-id]")).toHaveCount(72);
    expect(await page.evaluate(() => window.transitionCount)).toBe(0);
    await page.reload();
    await expect(page.locator("#browse-metadata")).toHaveAttribute(
      "data-page",
      "3",
    );
    await expect(page.locator("[data-recipe-id]")).toHaveCount(72);
  });
});

test.describe("cacheable history", () => {
  test("back and forward restore cached pages without transitions", async ({
    page,
    graphqlMocks,
  }) => {
    const id = randomUUID();
    await graphqlMocks.add([
      searchResults("cached", 1, 1, [id]),
      controls("owner"),
      identity("owner"),
      identity("owner"),
      recipeWithImage(id),
      ...detailFragments(id),
      ...detailLazy(id),
    ]);
    await page.addInitScript(() => {
      window.historyEvents = [];
      window.transitionCount = 0;
      for (const name of [
        "htmx:historyCacheHit",
        "htmx:historyCacheMissLoad",
      ]) {
        document.addEventListener(name, () => window.historyEvents.push(name));
      }
      const start = document.startViewTransition.bind(document);
      document.startViewTransition = (...args) => {
        window.transitionCount++;
        return start(...args);
      };
    });
    await page.goto("/?q=cached");
    const detailLoaded = Promise.all(
      ["inspirations", "similar"].map((suffix) =>
        page.waitForResponse(
          (response) =>
            new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
        ),
      ),
    );
    await page.locator(`[data-recipe-id="${id}"] a[slot=title]`).click();
    await expect(page).toHaveURL(`/recipe/${id}`);
    await expect(
      page.getByRole("heading", { name: `Mock ${id}`, exact: true }),
    ).toBeVisible();
    await expect(page.locator(".recipe-image")).toBeVisible();
    await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
    for (const response of await detailLoaded)
      expect(response.ok()).toBeTruthy();
    await page.evaluate(() => {
      window.historyEvents = [];
      window.transitionCount = 0;
    });
    for (let cycle = 0; cycle < 3; cycle++) {
      await page.goBack();
      await expect(page.getByRole("searchbox")).toHaveValue("cached");
      await expect(page.locator(`[data-recipe-id="${id}"]`)).toBeVisible();
      await expect(page.locator("footer-component footer")).toHaveCount(1);
      await expect
        .poll(() => page.evaluate(() => window.historyEvents))
        .toEqual(Array(cycle * 2 + 1).fill("htmx:historyCacheHit"));
      expect(await page.evaluate(() => window.transitionCount)).toBe(0);
      await page.goForward();
      await expect(
        page.getByRole("heading", { name: `Mock ${id}`, exact: true }),
      ).toBeVisible();
      await expect(page.locator(".recipe-image")).toBeVisible();
      await expect(page.locator("footer-component footer")).toHaveCount(1);
      await expect
        .poll(() => page.evaluate(() => window.historyEvents))
        .toEqual(Array(cycle * 2 + 2).fill("htmx:historyCacheHit"));
      expect(await page.evaluate(() => window.transitionCount)).toBe(0);
    }
  });

  test("restoring appended pages does not replay card entry animations", async ({
    page,
    graphqlMocks,
  }) => {
    const id = randomUUID();
    const ids = Array.from({ length: 25 }, (_, index) =>
      index === 0 ? id : `appended-${index}`,
    );
    await graphqlMocks.add([
      searchResults("appended", 1, 25, ids.slice(0, 24)),
      controls("owner"),
      identity("owner"),
      searchResults("appended", 2, 25, ids.slice(24)),
      identity("owner"),
      recipeById(id, []),
      ...detailFragments(id),
      ...detailLazy(id),
    ]);
    await page.goto("/?q=appended");
    await page.locator("#browse-pagination nav").scrollIntoViewIfNeeded();
    const appended = page.locator(`[data-recipe-id="${ids[24]}"]`);
    await expect(appended).toBeVisible();
    await expect(appended).not.toHaveAttribute("data-recipe-enter");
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
    for (const response of await Promise.all(lazyResponses))
      expect(response.ok()).toBeTruthy();
    await page.evaluate(() => {
      window.entryAnimations = 0;
      document.addEventListener("animationstart", (event) => {
        if (event.animationName === "recipe-card-enter")
          window.entryAnimations++;
      });
    });
    await page.goBack();
    await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
    await page.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(resolve)),
    );
    expect(await page.evaluate(() => window.entryAnimations)).toBe(0);
  });
});

test("a failed history cache miss renders a truthful error page", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  await graphqlMocks.add([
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
    {
      operationName: "BrowseSearch",
      variables: { options: { q: "boundary", page: 1, per_page: 24 } },
      response: {
        data: { ratingsOnline: false, searchRecipes: null },
        errors: [{ message: "search unavailable" }],
      },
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
