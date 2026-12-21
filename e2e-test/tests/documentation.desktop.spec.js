import { test, expect } from "@playwright/test";

test("Documentation opens from the application footer through ingress", async ({
  page,
}) => {
  await page.goto("/");
  await page
    .locator("footer")
    .getByRole("link", { name: "Documentation", exact: true })
    .click();

  // Keep this integration smoke test small: do not test navigation details or subpages.
  await expect(page.getByRole("banner")).toBeVisible();
  const navigation = page.getByRole("navigation", { name: "Documentation" });
  await expect(
    navigation.getByRole("button", { name: "Guides", exact: true }),
  ).toBeVisible();
  await expect(
    navigation.getByRole("button", { name: "Cookbooks", exact: true }),
  ).toBeVisible();
});
