import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  initialBrowse,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";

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
  let oldAborted = false;
  page.on("requestfailed", (request) => {
    if (new URL(request.url()).searchParams.get("q") === "old") {
      oldAborted = true;
    }
  });
  await page.addInitScript(() => {
    window.oldSearchCompleted = false;
    window.oldSearchSwapEvent = null;
    window.oldSearchSettled = false;
    const isOldSearch = (event) =>
      event.detail.requestConfig?.parameters.q === "old";
    document.addEventListener("htmx:beforeSwap", (event) => {
      if (isOldSearch(event)) window.oldSearchSwapEvent = event;
    });
    document.addEventListener("htmx:afterRequest", (event) => {
      if (isOldSearch(event)) window.oldSearchCompleted = true;
    });
    document.addEventListener("htmx:afterSettle", (event) => {
      if (isOldSearch(event)) window.oldSearchSettled = true;
    });
  });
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
  await expect
    .poll(
      async () =>
        oldAborted ||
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
  await expect(page.locator("[data-recipe-id=old]")).toHaveCount(0);
  await expect(page.locator("[data-recipe-id=new]")).toBeVisible();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(1);
  await expect(search).toBeFocused();
});
