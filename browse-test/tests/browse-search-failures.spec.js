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

test("rendered online failure removes previous-query cards without fallback", async ({
  page,
  graphqlMocks,
}) => {
  await manualSentinel(page);
  await graphqlMocks.add([
    ...initialBrowse(),
    browseServices(),
    searchResults("boundary", 1, 1, ["previous-query"]),
    browseServices(),
    {
      operationName: "BrowseSearch",
      variables: { options: { q: "failure", page: 1, per_page: 24 } },
      response: { data: null, errors: [{ message: "search unavailable" }] },
    },
  ]);
  await page.goto("/");
  const input = page.getByRole("searchbox");
  await input.fill("boundary");
  await input.press("Enter");
  await expect(page.locator("[data-recipe-id]")).toHaveCount(1);
  await input.fill("failure");
  await input.press("Enter");
  await expect(
    page.getByText("Rezepte konnten nicht geladen werden.", { exact: true }),
  ).toBeVisible();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(0);
  await expect(input).toBeEnabled();
  await expect(
    page.getByLabel("Sortieren nach", { exact: true }),
  ).toBeEnabled();
  await expect(
    page.getByText("Suche nicht verfügbar. Alle Rezepte werden angezeigt."),
  ).toHaveCount(0);
});

for (const failure of ["network", "502"]) {
  const fail = (route) =>
    failure === "network"
      ? route.abort("failed")
      : route.fulfill({
          status: 502,
          contentType: "text/plain",
          body: "Bad Gateway",
        });

  test(`first-page ${failure} failure clears stale cards and reports failure`, async ({
    page,
    graphqlMocks,
  }) => {
    await manualSentinel(page);
    await graphqlMocks.add([
      ...initialBrowse(),
      browseServices(),
      searchResults("boundary", 1, 1, ["previous-query"]),
    ]);
    await page.route(/\/\?[^#]*\bq=/, (route) =>
      new URL(route.request().url()).searchParams.get("q") === "failure"
        ? fail(route)
        : route.fallback(),
    );
    await page.goto("/");
    const input = page.getByRole("searchbox");
    await input.fill("boundary");
    await input.press("Enter");
    await expect(page.locator("[data-recipe-id]")).toHaveCount(1);
    await input.fill("failure");
    await input.press("Enter");
    await expect(page.getByRole("status")).toHaveText(
      "Rezepte konnten nicht geladen werden.",
    );
    await expect(page.locator("[data-recipe-id]")).toHaveCount(0);
    await expect(page.locator("[data-add-recipe]")).toHaveCount(1);
    await expect(page.locator("#browse-metadata")).toHaveAttribute(
      "data-kind",
      "error",
    );
    await expect(page).toHaveTitle(
      "Rezepte konnten nicht geladen werden | RezeptDB",
    );
    await expect(input).toBeFocused();
  });

  test(`append ${failure} failure retains cards/title, stops auto-loading and permits retry`, async ({
    page,
    graphqlMocks,
  }) => {
    await manualSentinel(page);
    await graphqlMocks.add([
      ...initialBrowse(),
      browseServices(),
      searchResults("boundary", 1, 48, ["filtered"]),
      browseServices(),
      searchResults("boundary", 2, 48, ["next"]),
    ]);
    const requested = [];
    let failed = false;
    await page.route(/\/\?[^#]*\bq=/, (route) => {
      const number = Number(
        new URL(route.request().url()).searchParams.get("page") || 1,
      );
      requested.push(number);
      if (number === 2 && !failed) {
        failed = true;
        return fail(route);
      }
      return route.fallback();
    });
    await page.goto("/");
    await page.getByRole("searchbox").fill("boundary");
    await page.getByRole("searchbox").press("Enter");
    await expect(page.locator("[data-recipe-id=filtered]")).toBeVisible();
    await triggerSentinel(page);
    await expect(page.locator("#browse-pagination [role=alert]")).toHaveText(
      "Weitere Rezepte konnten nicht geladen werden.",
    );
    await expect(page.locator("[data-recipe-id=filtered]")).toHaveCount(1);
    await expect(page).toHaveTitle("48 Rezepte für 'boundary' | RezeptDB");
    await expect(page.locator("[data-add-recipe]")).toHaveCount(1);
    await triggerSentinel(page);
    expect(requested).toEqual([1, 2]);
    await page.getByRole("button", { name: "Erneut versuchen" }).click();
    await expect(page.locator("#browse-metadata")).toHaveAttribute(
      "data-page",
      "2",
    );
    await expect(page.locator("[data-recipe-id]")).toHaveCount(2);
    expect(requested).toEqual([1, 2, 2]);
  });
}
