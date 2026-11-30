import { test, expect } from "@playwright/test";

test("Design Storybook boots and renders representative stories", async ({
  page,
}) => {
  const browserErrors = [];
  page.on("console", (message) => {
    if (message.type() === "error") browserErrors.push(message.text());
  });
  page.on("pageerror", (error) => browserErrors.push(error.message));

  const response = await page.goto("/design/");
  expect(response?.ok()).toBeTruthy();
  await expect(
    page.locator('#storybook-explorer-menu, nav[aria-label="Main"]').first(),
  ).toBeVisible();

  const indexResponse = await page.request.get("/design/index.json");
  expect(indexResponse.ok()).toBeTruthy();
  const index = await indexResponse.json();
  const stories = Object.values(index.entries ?? {})
    .filter((entry) => entry.type === "story")
    .slice(0, 2);
  expect(stories.length).toBeGreaterThan(0);

  for (const story of stories) {
    const storyResponse = await page.goto(
      `/design/iframe.html?id=${encodeURIComponent(story.id)}&viewMode=story`,
    );
    expect(storyResponse?.ok()).toBeTruthy();
    await expect(page.locator("#storybook-root")).toBeVisible();
    await expect(page.locator("#storybook-root")).not.toBeEmpty();
  }

  expect(browserErrors).toEqual([]);
});
