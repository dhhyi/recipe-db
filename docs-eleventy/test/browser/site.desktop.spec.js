import { expect, test } from "@playwright/test";

for (const base of ["/", "/manual/"]) {
  test(`renders, searches both pages and navigates at ${base}`, async ({
    page,
  }) => {
    await page.goto(base);
    await expect(
      page.getByRole("heading", { name: "Recipe DB", level: 1 }),
    ).toBeVisible();
    const diagram = page.locator(".mermaid svg");
    await expect(diagram).toBeVisible();
    for (const label of ["Visitor", "Documentation", "Search"]) {
      await expect(diagram.getByText(label, { exact: true })).toBeVisible();
    }

    const search = page.getByRole("textbox", { name: "Search" });
    await search.fill("microservice");
    const homeResult = page.locator(`#search a[href="${base}"]`);
    await expect(homeResult).toHaveText("Recipe DB");
    await search.fill("screenshots");
    const testingResult = page.locator(`#search a[href="${base}testing/"]`);
    await expect(testingResult).toHaveText("Testing guide");
    await testingResult.click();
    await expect(
      page.getByRole("heading", { name: "Testing guide", level: 1 }),
    ).toBeVisible();
    await expect(page.locator("main table").first()).toBeVisible();
    await expect(page.locator("main pre code").first()).toBeVisible();
    await page.getByRole("link", { name: "Home", exact: true }).click();
    await expect(page).toHaveURL(new RegExp(`${base.replaceAll("/", "\\/")}$`));
    await page.getByRole("link", { name: "Testing", exact: true }).click();
    await expect(page).toHaveURL(
      new RegExp(`${base.replaceAll("/", "\\/")}testing\\/$`),
    );
  });
}
