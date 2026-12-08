import { expect, test } from "./graphql-mocks.js";
import {
  initialBrowse,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";
import { controls } from "./degraded.helpers.js";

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
    searchResults("boundary", 1, 1, ["previous-query"]),
    {
      operationName: "BrowseSearch",
      variables: { options: { q: "failure", page: 1, per_page: 24 } },
      response: {
        data: { ratingsOnline: false, searchRecipes: null },
        errors: [{ message: "search unavailable" }],
      },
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
      searchResults("boundary", 1, 48, ["filtered"]),
      searchResults("boundary", 2, 48, ["filtered", "next"]),
    ]);
    const requested = [];
    let failed = false;
    let releaseRetry;
    let retryStarted;
    const retryGate = new Promise((resolve) => {
      releaseRetry = resolve;
    });
    const retryRequestStarted = new Promise((resolve) => {
      retryStarted = resolve;
    });
    await page.route(/\/\?[^#]*\bq=/, async (route) => {
      const number = Number(
        new URL(route.request().url()).searchParams.get("page") || 1,
      );
      requested.push(number);
      if (number === 2 && !failed) {
        failed = true;
        return fail(route);
      }
      if (number === 2) {
        retryStarted();
        await retryGate;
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
    await expect(page.locator("[data-recipe-id=unfiltered]")).toHaveCount(0);
    await expect(page).toHaveTitle("48 Rezepte für 'boundary' | RezeptDB");
    await expect(page.locator("[data-add-recipe]")).toHaveCount(1);
    await triggerSentinel(page);
    expect(requested).toEqual([1, 2]);
    const retry = page.getByRole("button", {
      name: "Erneut versuchen",
      exact: true,
    });
    await expect(retry).toBeVisible();
    await retry.click();
    try {
      await retryRequestStarted;
      await expect(retry).toBeDisabled();
      await expect(retry).toHaveAttribute("aria-busy", "true");
    } finally {
      releaseRetry();
    }
    await expect(page.locator("#browse-metadata")).toHaveAttribute(
      "data-page",
      "2",
    );
    await expect(page.locator("[data-recipe-id]")).toHaveCount(2);
    await expect(page.locator("[data-recipe-id=filtered]")).toHaveCount(1);
    await expect(page.locator("[data-recipe-id=next]")).toBeVisible();
    expect(requested).toEqual([1, 2, 2]);
  });
}

test("offline during append replaces filtered cards with a disabled fallback", async ({
  page,
  graphqlMocks,
}) => {
  await manualSentinel(page);
  await graphqlMocks.add([
    ...initialBrowse(),
    searchResults("boundary", 1, 48, ["filtered"]),
    {
      operationName: "BrowseSearch",
      variables: { options: { q: "boundary", page: 2, per_page: 24 } },
      response: {
        data: { ratingsOnline: false, searchRecipes: null },
        errors: [
          {
            message: "Search unavailable",
            path: ["searchRecipes"],
            extensions: {
              code: "service-unavailable",
              status: 503,
              service: "search",
            },
          },
        ],
      },
    },
    {
      operationName: "Overview",
      variables: {},
      response: {
        data: {
          recipes: [
            {
              id: "unfiltered",
              name: "Recipe unfiltered",
              tags: [],
              image: null,
              rating: null,
            },
          ],
          ratingsOnline: false,
        },
      },
    },
    controls("owner"),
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
  await expect(page.locator("[data-recipe-id=filtered]")).toBeVisible();
  await triggerSentinel(page);
  await expect(
    page.getByText("Suche nicht verfügbar. Alle Rezepte werden angezeigt.", {
      exact: true,
    }),
  ).toBeVisible();
  await expect(page.locator("[data-recipe-id=filtered]")).toHaveCount(0);
  await expect(page.locator("[data-recipe-id=unfiltered]")).toHaveCount(1);
  await expect(page.getByRole("searchbox")).toBeDisabled();
  await expect(
    page.getByLabel("Sortieren nach", { exact: true }),
  ).toBeDisabled();
  await expect(page).toHaveTitle("Alle Rezepte | RezeptDB");
  await triggerSentinel(page);
  expect(requested).toEqual([1, 2]);
  await expect(page.locator("[data-add-recipe]")).toHaveCount(1);
});
