import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  initialBrowse,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";

test("typing debounces by 300ms while Enter and sorting submit immediately", async ({
  page,
  graphqlMocks,
}) => {
  const updatedSort = "updated_at:desc,recipe_id_sort:asc";
  await manualSentinel(page);
  await page.clock.install({ time: new Date("2026-01-01T00:00:00Z") });
  await graphqlMocks.add([
    ...initialBrowse(),
    browseServices(),
    searchResults("boundary", 1, 1, ["boundary"]),
    browseServices(),
    searchResults("enter", 1, 1, ["enter"]),
    browseServices(),
    searchResults("enter", 1, 1, ["enter"], updatedSort),
  ]);
  const queries = [];
  page.on("request", (request) => {
    const url = new URL(request.url());
    if (url.pathname === "/" && url.searchParams.has("q")) {
      queries.push([
        url.searchParams.get("q"),
        url.searchParams.get("sort_by") || null,
      ]);
    }
  });
  await page.goto("/");
  await page.clock.pauseAt(new Date("2026-01-01T00:00:01Z"));
  const input = page.getByRole("searchbox");
  await input.fill("bound");
  await page.clock.runFor(200);
  expect(queries).toEqual([]);
  await input.fill("boundary");
  await page.clock.runFor(299);
  expect(queries).toEqual([]);
  await page.clock.runFor(1);
  await expect.poll(() => queries).toEqual([["boundary", null]]);
  await expect(page.locator("[data-recipe-id=boundary]")).toBeVisible();
  await input.fill("enter");
  await input.press("Enter");
  await expect.poll(() => queries).toHaveLength(2);
  await expect(page.locator("[data-recipe-id=enter]")).toBeVisible();
  await page
    .getByLabel("Sortieren nach", { exact: true })
    .selectOption(updatedSort);
  await expect.poll(() => queries).toHaveLength(3);
  expect(queries[2]).toEqual(["enter", updatedSort]);
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-sort-by",
    updatedSort,
  );
  await input.blur();
  await page.clock.runFor(400);
  expect(queries).toHaveLength(3);
});
