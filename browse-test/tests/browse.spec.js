import { test, expect } from "@playwright/test";

test("opens Browse", async ({ page }) => {
  const response = await page.goto("/");
  expect(response).not.toBeNull();
  expect(response.ok()).toBe(true);
  await expect(
    page.getByRole("heading", { name: "Alle Rezepte", exact: true }),
  ).toBeVisible();
});
