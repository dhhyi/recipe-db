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
  const navigation = page.getByRole("navigation", { name: "Documentation" });
  await expect(
    navigation
      .locator(":scope > ul:last-child > li")
      .locator(":scope > a, :scope > details > summary"),
  ).toHaveText(["Home", "Guides", "Cookbooks", "Projects"]);
  const guides = navigation
    .locator("details")
    .filter({ has: page.getByText("Guides", { exact: true }) });
  await guides.locator("summary").click();
  await expect(
    guides.getByRole("link", { name: "Documentation standards" }),
  ).toBeVisible();
  await expect(
    guides.getByRole("link", { name: "Testing", exact: true }),
  ).toBeVisible();
  const cookbooks = navigation
    .locator("details")
    .filter({ has: page.getByText("Cookbooks", { exact: true }) });
  await cookbooks.locator("summary").click();
  await expect(
    cookbooks.getByRole("link", { name: "Documentation site" }),
  ).toBeVisible();
  const projects = navigation
    .locator("details")
    .filter({ has: page.getByText("Projects", { exact: true }) });
  await projects.locator("summary").click();
  await expect(projects.getByRole("link", { name: "Overview" })).toBeVisible();
  await expect(projects.getByRole("link", { name: "Recipes" })).toBeVisible();
});
