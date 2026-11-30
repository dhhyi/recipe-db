import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  initialBrowse,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";

async function triggerSentinel(page) {
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await page.evaluate(() => window.triggerBrowseSentinel());
}

test("sentinel loading serializes requests, deduplicates and stops at the end", async ({
  page,
  graphqlMocks,
}) => {
  await manualSentinel(page);
  const ids = (start, count) =>
    Array.from({ length: count }, (_, index) => `batch-${start + index}`);
  await graphqlMocks.add([
    ...initialBrowse(),
    browseServices(),
    searchResults("boundary", 1, 73, ids(0, 24)),
    browseServices(),
    searchResults("boundary", 2, 73, ids(23, 24)),
    browseServices(),
    searchResults("boundary", 3, 73, ["batch-0", "batch-24", ...ids(47, 22)]),
    browseServices(),
    searchResults("boundary", 4, 73, ids(69, 3)),
  ]);
  const requested = [];
  let releaseSecond;
  const secondPending = new Promise((resolve) => {
    releaseSecond = resolve;
  });
  await page.route(/\/\?[^#]*\bq=/, async (route) => {
    const url = new URL(route.request().url());
    const pageNumber = Number(url.searchParams.get("page") || 1);
    requested.push(pageNumber);
    if (pageNumber === 2) await secondPending;
    return route.fallback();
  });
  await page.goto("/");
  await page.getByRole("searchbox").fill("boundary");
  await page.getByRole("searchbox").press("Enter");
  await expect(page.locator("[data-recipe-id]")).toHaveCount(24);
  await page.locator("[data-recipe-id=batch-0]").evaluate((card) => {
    card.dataset.originalNode = "true";
  });
  try {
    await triggerSentinel(page);
    await expect.poll(() => requested).toEqual([1, 2]);
    await triggerSentinel(page);
  } finally {
    releaseSecond();
  }
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-page",
    "2",
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(47);
  await expect(page.locator("[data-recipe-id=batch-0]")).toHaveAttribute(
    "data-original-node",
    "true",
  );
  await triggerSentinel(page);
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-page",
    "3",
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(69);
  await expect(page.locator("[data-recipe-id=batch-0]")).toHaveCount(1);
  await expect(page.locator("[data-recipe-id=batch-24]")).toHaveCount(1);
  await triggerSentinel(page);
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-page",
    "4",
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(72);
  await expect(page.getByRole("status")).toHaveText(
    "73 Rezepte gefunden. Alle Rezepte geladen.",
  );
  await expect(page.locator("#browse-pagination")).toHaveCount(0);
  await triggerSentinel(page);
  await expect(
    page.getByRole("button", { name: "Erneut versuchen" }),
  ).toHaveCount(0);
  await expect(page.locator("[data-add-recipe]")).toHaveCount(1);
  expect(requested).toEqual([1, 2, 3, 4]);
});

for (const [kind, ids] of [
  ["empty", []],
  ["duplicate-only", ["page-1"]],
]) {
  test(`a ${kind} page still advances using found metadata`, async ({
    page,
    graphqlMocks,
  }) => {
    await manualSentinel(page);
    await graphqlMocks.add([
      ...initialBrowse(),
      browseServices(),
      searchResults("boundary", 1, 49, ["page-1"]),
      browseServices(),
      searchResults("boundary", 2, 49, ids),
      browseServices(),
      searchResults("boundary", 3, 49, ["page-1", "page-3"]),
    ]);
    const requested = [];
    page.on("request", (request) => {
      const url = new URL(request.url());
      if (url.pathname === "/" && url.searchParams.get("q") === "boundary") {
        requested.push(Number(url.searchParams.get("page") || 1));
      }
    });
    await page.goto("/");
    await page.getByRole("searchbox").fill("boundary");
    await page.getByRole("searchbox").press("Enter");
    await expect(page.locator("[data-recipe-id]")).toHaveCount(1);
    await expect(page.locator(".htmx-settling")).toHaveCount(0);
    await page.evaluate(() => window.triggerBrowseSentinel());
    await expect(page.locator("#browse-metadata")).toHaveAttribute(
      "data-page",
      "2",
    );
    await expect(page.locator("[data-recipe-id]")).toHaveCount(1);
    await expect(page.locator(".htmx-settling")).toHaveCount(0);
    await page.evaluate(() => window.triggerBrowseSentinel());
    await expect(page.locator("[data-recipe-id]")).toHaveCount(2);
    await expect(page.locator("[data-recipe-id=page-1]")).toHaveCount(1);
    await expect(page.locator("[data-recipe-id=page-3]")).toHaveCount(1);
    expect(requested).toEqual([1, 2, 3]);
  });
}
