import { test, expect } from "@playwright/test";

test("Documentation opens from the application footer and searches through ingress", async ({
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

  await navigation
    .getByRole("link", { name: "Search documentation", exact: true })
    .click();
  await expect(page).toHaveURL(/\/documentation\/_find\/$/);

  const search = page.getByRole("searchbox", { name: "Search documentation" });
  await expect(search).toBeVisible();
  await expect(page.locator("#documentation-search-results")).toBeEmpty();

  await search.fill("Eleventy");
  await expect(
    page.locator("#documentation-search-results").getByRole("link").first(),
  ).toBeVisible();

  await search.fill("definitely-no-documentation-match");
  await expect(
    page.getByRole("status").filter({ hasText: "No results found." }),
  ).toBeVisible();
});
