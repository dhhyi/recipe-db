import { test, expect } from "../../fixtures.js";
import { graphqlMocks, identityHtml } from "./maintenance.mocks.js";

test.describe("direct visits during maintenance", () => {
  test.use({
    graphqlMocks: [graphqlMocks, { scope: "test" }],
    identityHtml,
  });

  test("shows the maintenance page and header indicator", async ({ page }) => {
    await page.goto("/images-edit/test-recipe");

    await expect(
      page.getByRole("heading", { name: "Wartungsarbeiten" }),
    ).toBeVisible();
    await expect(page.getByRole("alert")).toContainText(
      "Bearbeiten vorübergehend deaktiviert",
    );
    await expect(
      page.getByRole("link", { name: "Zurück zum Rezept" }),
    ).toHaveAttribute("href", "/recipe/test-recipe");
    await expect(page.getByLabel("Bild hinzufügen")).toHaveCount(0);
    await expect(
      page.getByLabel(
        "Wartungsarbeiten: Lesen bleibt verfügbar; Bearbeiten ist vorübergehend deaktiviert. Es kann zu Unterbrechungen kommen.",
      ),
    ).toBeVisible();
  });
});
