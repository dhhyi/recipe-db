import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { browseIdentity, recipeById } from "./bring-link.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";

test("inspirations recover from a network failure", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const path = `/recipe/${id}/inspirations`;
  const lazy = detailLazy(id);
  lazy[0].response.data.recipe.inspirations = [
    { url: "https://example.com/inspiration", extracted: null },
  ];
  await graphqlMocks.add([
    browseIdentity(),
    recipeById(id, []),
    ...detailFragments(id),
    ...lazy,
  ]);

  let failed = false;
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
      if (!failed) {
        failed = true;
        await route.abort("failed");
        return;
      }
      retryStarted();
      await retryGate;
      await route.fallback();
    },
  );
  const similarResponse = page.waitForResponse(
    (response) => new URL(response.url()).pathname === `/recipe/${id}/similar`,
  );
  try {
    await page.goto(`/recipe/${id}`);
    await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
    expect((await similarResponse).ok()).toBeTruthy();
    const placeholder = page.locator("#recipe-inspirations");
    await placeholder.scrollIntoViewIfNeeded();
    const error = placeholder.locator(".feedback.error");
    await expect(error).toBeVisible();
    await expect(error).toHaveText(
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
    expect((await response).ok()).toBeTruthy();
    await expect(placeholder).toHaveCount(0);
    await expect(
      page.getByRole("link", { name: "https://example.com/inspiration" }),
    ).toBeVisible();
  } finally {
    releaseRetry();
  }
});
