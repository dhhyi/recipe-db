import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  initialBrowse,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";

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
