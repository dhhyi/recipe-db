import { test, expect } from "@playwright/test";

test("Documentation opens from the application footer through ingress", async ({
  page,
}) => {
  await page.goto("/");
  await page
    .locator("footer")
    .getByRole("link", { name: "Documentation", exact: true })
    .click();

  await expect(page).toHaveURL(/\/documentation\/$/);
  await expect(
    page.getByRole("link", { name: "Recipe DB home" }).locator("svg"),
  ).toBeVisible();
  await expect(
    page.getByRole("heading", { name: "Recipe DB", exact: true, level: 1 }),
  ).toBeVisible();
  await expect(
    page
      .getByRole("navigation")
      .getByRole("link", { name: "Testing", exact: true }),
  ).toBeVisible();
});
