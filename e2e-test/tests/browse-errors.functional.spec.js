import { test, expect } from "./fixtures.js";
import { allowDesignAssets } from "./browse-error.helpers.js";

async function expectErrorPage(page, { status, title, message }) {
  await expect(page).toHaveTitle(title);
  await expect(page.locator("header-component")).toHaveCount(1);
  await expect(page.locator("main")).toHaveCount(1);
  await expect(page.locator("main > p")).toHaveText(message);
  await expect(page.locator("main").locator("form, h1, a, button")).toHaveCount(
    0,
  );
  await expect(page.locator('link[href="/design/styles.css"]')).toHaveCount(1);
  expect(status).toBeGreaterThanOrEqual(400);
}

test("direct full-page errors keep their status, shared layout, and message", async ({
  page,
}) => {
  await allowDesignAssets(page);
  for (const testCase of [
    {
      path: "/recipe/missing-recipe",
      status: 404,
      title: "Rezept nicht gefunden | RezeptDB",
      message: "Rezept nicht gefunden.",
    },
    {
      path: "/does-not-exist",
      status: 404,
      title: "Seite nicht gefunden | RezeptDB",
      message: "Seite nicht gefunden.",
    },
    {
      path: "/?page=invalid",
      status: 400,
      title: "Ungültige Suchparameter | RezeptDB",
      message: "Ungültige Suchparameter.",
    },
    {
      path: "/?sort_by=unknown_sort_field%3Adesc",
      status: 400,
      title: "Sortierung konnte nicht angewendet werden | RezeptDB",
      message: "Sortierung konnte nicht angewendet werden.",
    },
  ]) {
    const response = await page.goto(testCase.path);
    expect(response.status()).toBe(testCase.status);
    await expectErrorPage(page, testCase);
  }
});

test("inspirations recover from a network failure", async ({
  page,
  basicRecipe,
}) => {
  await allowDesignAssets(page);
  const path = `/recipe/${basicRecipe.id}/inspirations`;
  let failed = true;
  let releaseRetry;
  let retryStarted;
  const retryGate = new Promise((resolve) => {
    releaseRetry = resolve;
  });
  const retryRequestStarted = new Promise((resolve) => {
    retryStarted = resolve;
  });
  await page.route(
    (url) => new URL(url).pathname === path,
    async (route) => {
      if (failed) {
        failed = false;
        await route.abort("failed");
        return;
      }
      retryStarted();
      await retryGate;
      await route.fallback();
    },
  );
  await page.goto(`/recipe/${basicRecipe.id}`);
  const placeholder = page.locator("#recipe-inspirations");
  await placeholder.scrollIntoViewIfNeeded();
  await expect(placeholder.locator(".feedback.error")).toHaveText(
    "Inspirationen konnten nicht geladen werden.",
  );
  const retry = placeholder.getByRole("button", {
    name: "Erneut versuchen",
    exact: true,
  });
  await expect(retry).toBeVisible();
  const response = page.waitForResponse(
    (result) => new URL(result.url()).pathname === path,
  );
  await retry.click();
  await retryRequestStarted;
  await expect(retry).toBeDisabled();
  await expect(retry).toHaveAttribute("aria-busy", "true");
  releaseRetry();
  await response;
  await expect(
    page.locator("#recipe-inspirations .feedback.error"),
  ).toHaveCount(0);
});
