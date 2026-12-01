import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  initialBrowse,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";

async function observeSearch(page, query, number) {
  let aborted = false;
  let originalRequest;
  page.on("request", (request) => {
    const url = new URL(request.url());
    if (
      !originalRequest &&
      url.pathname === "/" &&
      url.searchParams.get("q") === query &&
      Number(url.searchParams.get("page") || 1) === number
    ) {
      originalRequest = request;
    }
  });
  page.on("requestfailed", (request) => {
    if (request === originalRequest) {
      aborted = true;
    }
  });
  await page.addInitScript(
    ({ query, number }) => {
      window.oldSearchCompleted = false;
      window.oldSearchSwapEvent = null;
      window.oldSearchSettled = false;
      let oldXHR;
      document.addEventListener("htmx:beforeRequest", (event) => {
        const parameters = event.detail.requestConfig?.parameters;
        if (
          !oldXHR &&
          parameters?.q === query &&
          Number(parameters.page || 1) === number
        ) {
          oldXHR = event.detail.xhr;
        }
      });
      const isOldSearch = (event) => oldXHR && event.detail.xhr === oldXHR;
      document.addEventListener("htmx:beforeSwap", (event) => {
        if (isOldSearch(event)) window.oldSearchSwapEvent = event;
      });
      document.addEventListener("htmx:afterRequest", (event) => {
        if (isOldSearch(event)) window.oldSearchCompleted = true;
      });
      document.addEventListener("htmx:afterSettle", (event) => {
        if (isOldSearch(event)) window.oldSearchSettled = true;
      });
    },
    { query, number },
  );
  return async () => {
    await expect
      .poll(
        async () =>
          aborted ||
          (await page.evaluate(() => {
            const swap = window.oldSearchSwapEvent;
            return (
              window.oldSearchCompleted &&
              (!swap ||
                swap.defaultPrevented ||
                !swap.detail.shouldSwap ||
                window.oldSearchSettled)
            );
          })),
      )
      .toBe(true);
  };
}

test("a superseded first-page response cannot replace a newer query", async ({
  page,
  graphqlMocks,
}) => {
  await manualSentinel(page);
  await graphqlMocks.add([
    ...initialBrowse(),
    browseServices(),
    searchResults("old", 1, 1, ["old"]),
    browseServices(),
    searchResults("new", 1, 1, ["new"]),
  ]);
  let release;
  let oldStarted;
  let oldFinished;
  const started = new Promise((resolve) => {
    oldStarted = resolve;
  });
  const finished = new Promise((resolve) => {
    oldFinished = resolve;
  });
  const pending = new Promise((resolve) => {
    release = resolve;
  });
  const waitForOldSearch = await observeSearch(page, "old", 1);
  await page.route(/\/\?[^#]*\bq=/, async (route) => {
    if (new URL(route.request().url()).searchParams.get("q") !== "old") {
      return route.fallback();
    }
    const response = await route.fetch();
    expect(response.status()).toBe(200);
    expect(await response.text()).toContain('data-recipe-id="old"');
    oldStarted();
    await pending;
    await route.fulfill({ response });
    oldFinished();
  });
  await page.goto("/");
  const search = page.getByRole("searchbox");
  await search.fill("old");
  await search.press("Enter");
  await started;
  try {
    await search.fill("new");
    await expect(page.locator("[data-recipe-id=new]")).toBeVisible();
  } finally {
    release();
  }
  await finished;
  await waitForOldSearch();
  await expect(page.locator("[data-recipe-id=old]")).toHaveCount(0);
  await expect(page.locator("[data-recipe-id=new]")).toBeVisible();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(1);
  await expect(search).toBeFocused();
});

for (const action of ["sort", "query"]) {
  test(`a ${action} change cancels an older append generation`, async ({
    page,
    graphqlMocks,
  }) => {
    const updatedSort = "updated_at:desc,recipe_id_sort:asc";
    await manualSentinel(page);
    await graphqlMocks.add([
      ...initialBrowse(),
      browseServices(),
      searchResults("boundary", 1, 48, ["old-1"]),
      browseServices(),
      searchResults("boundary", 2, 48, ["old-2"]),
      browseServices(),
      searchResults(
        action === "query" ? "new" : "boundary",
        1,
        48,
        ["new-state"],
        action === "sort" ? updatedSort : "",
      ),
    ]);
    const waitForOldSearch = await observeSearch(page, "boundary", 2);
    let release;
    let appendStarted;
    let appendFinished;
    const pending = new Promise((resolve) => {
      release = resolve;
    });
    const started = new Promise((resolve) => {
      appendStarted = resolve;
    });
    const finished = new Promise((resolve) => {
      appendFinished = resolve;
    });
    await page.route(/\/\?[^#]*\bq=/, async (route) => {
      if (new URL(route.request().url()).searchParams.get("page") !== "2") {
        return route.fallback();
      }
      const response = await route.fetch();
      expect(response.status()).toBe(200);
      expect(await response.text()).toContain('data-recipe-id="old-2"');
      appendStarted();
      await pending;
      await route.fulfill({ response });
      appendFinished();
    });
    await page.goto("/");
    await page.getByRole("searchbox").fill("boundary");
    await page.getByRole("searchbox").press("Enter");
    await expect(page.locator("[data-recipe-id=old-1]")).toBeVisible();
    await expect(page.locator(".htmx-settling")).toHaveCount(0);
    await page.evaluate(() => window.triggerBrowseSentinel());
    await started;
    try {
      if (action === "sort") {
        await page
          .getByLabel("Sortieren nach", { exact: true })
          .selectOption(updatedSort);
      } else {
        await page.getByRole("searchbox").fill("new");
      }
      await expect(page.locator("[data-recipe-id=new-state]")).toBeVisible();
    } finally {
      release();
    }
    await finished;
    await waitForOldSearch();
    await expect(page.locator("[data-recipe-id=old-2]")).toHaveCount(0);
    await expect(page.locator("[data-recipe-id=new-state]")).toBeVisible();
    await expect(page.locator("[data-recipe-id]")).toHaveCount(1);
    await expect(page.locator("#browse-metadata")).toHaveAttribute(
      "data-page",
      "1",
    );
  });
}

test("returning to the same query cannot revive its older response", async ({
  page,
  graphqlMocks,
}) => {
  await manualSentinel(page);
  await graphqlMocks.add([
    ...initialBrowse(),
    browseServices(),
    searchResults("old", 1, 99, ["stale"]),
    browseServices(),
    searchResults("new", 1, 1, ["new"]),
    browseServices(),
    searchResults("old", 1, 1, ["old"]),
  ]);
  const waitForOldSearch = await observeSearch(page, "old", 1);
  let release;
  let oldStarted;
  let oldFinished;
  let oldRequests = 0;
  const pending = new Promise((resolve) => {
    release = resolve;
  });
  const started = new Promise((resolve) => {
    oldStarted = resolve;
  });
  const finished = new Promise((resolve) => {
    oldFinished = resolve;
  });
  await page.route(/\/\?[^#]*\bq=/, async (route) => {
    const query = new URL(route.request().url()).searchParams.get("q");
    if (query !== "old" || ++oldRequests !== 1) {
      return route.fallback();
    }
    const response = await route.fetch();
    expect(response.status()).toBe(200);
    expect(await response.text()).toContain('data-recipe-id="stale"');
    oldStarted();
    await pending;
    await route.fulfill({ response });
    oldFinished();
  });
  await page.goto("/");
  const input = page.getByRole("searchbox");
  await input.fill("old");
  await input.press("Enter");
  await started;
  try {
    await input.fill("new");
    await expect(page.locator("[data-recipe-id=new]")).toBeVisible();
    await input.fill("old");
    await input.press("Enter");
    await expect(page.locator("[data-recipe-id=old]")).toBeVisible();
  } finally {
    release();
  }
  await finished;
  await waitForOldSearch();
  await expect(page.locator("[data-recipe-id=stale]")).toHaveCount(0);
  await expect(page.locator("[data-recipe-id=old]")).toBeVisible();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(1);
  await expect(page).toHaveTitle("1 Rezept für 'old' | RezeptDB");
});
