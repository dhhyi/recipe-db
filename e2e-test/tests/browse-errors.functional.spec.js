import { test, expect } from "./fixtures.js";
import { allowDesignAssets } from "./browse-error.helpers.js";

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
