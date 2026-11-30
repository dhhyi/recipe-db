import { expect, test } from "./graphql-mocks.js";
import {
  controls,
  expectHeader,
  identity,
  overview,
  recipes,
  screenshot,
} from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: overview when auxiliary services are unavailable`, async ({
    page,
    graphqlMocks,
  }) => {
    await graphqlMocks.add([...overview(), controls(role), identity(role)]);
    const response = await page.goto("/");
    expect(response.status()).toBe(200);
    await expectHeader(page, role);
    await expect(page.getByRole("heading", { level: 1 })).toHaveText(
      "Alle Rezepte",
    );
    await expect(page.locator("#browse-metadata")).toHaveAttribute(
      "data-kind",
      "fallback",
    );
    await expect(page.locator("#browse-metadata")).toHaveText(
      "Suche nicht verfügbar. Alle Rezepte werden angezeigt.",
    );
    await expect(page.locator("#browse-query")).toBeDisabled();
    await expect(
      page.getByRole("button", { name: "Suchen", exact: true }),
    ).toBeDisabled();
    await expect(
      page.getByRole("combobox", { name: "Sortieren nach" }),
    ).toBeDisabled();
    await expect(page.locator("[data-recipe-id] h2")).toHaveText(
      recipes.map((recipe) => recipe.name),
    );
    await expect(
      page.locator('main img[itemprop="image"], main rating-component'),
    ).toHaveCount(0);
    await expect(page.locator("main [data-recipe-tag]")).toHaveCount(0);
    await page.evaluate(() =>
      customElements.whenDefined("recipe-tile-component"),
    );
    const placeholders = page.locator("recipe-tile-component .fallback-image");
    await expect(placeholders).toHaveCount(recipes.length);
    for (const placeholder of await placeholders.all()) {
      await expect(placeholder).toBeVisible();
      await expect
        .poll(() =>
          placeholder.evaluate((image) => image.decode().then(() => true)),
        )
        .toBe(true);
    }
    await expect(page).toHaveScreenshot(
      await screenshot(page, role, "degraded-overview.png"),
      {
        fullPage: true,
      },
    );
  });
}
