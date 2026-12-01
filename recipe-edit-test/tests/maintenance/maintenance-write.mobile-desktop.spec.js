import { test, expect } from "../../fixtures.js";
import { graphqlMocks, identityHtml } from "./maintenance-write.mocks.js";

test.describe("writes interrupted by maintenance", () => {
  test.use({
    graphqlMocks: [graphqlMocks, { scope: "test" }],
    identityHtml,
  });

  test("replaces a save error with the maintenance page", async ({ page }) => {
    await page.goto("/edit/recipe-1");

    const name = page.getByRole("textbox", { name: "Name", exact: true });
    await name.fill("Soup updated");
    await page.getByRole("button", { name: "Speichern", exact: true }).click();

    await expect(
      page.getByRole("heading", { name: "Wartungsarbeiten" }),
    ).toBeVisible();
    await expect(page.getByRole("status")).toContainText(
      "Bearbeiten vorübergehend deaktiviert",
    );
    await expect(page.locator("form")).toHaveCount(0);
  });
});
