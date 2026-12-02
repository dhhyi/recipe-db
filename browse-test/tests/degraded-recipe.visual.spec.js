import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import {
  controls,
  detail,
  expectHeader,
  identity,
  recipes,
  screenshot,
} from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: recipe when auxiliary services are unavailable`, async ({
    page,
    graphqlMocks,
  }) => {
    const id = randomUUID();
    await graphqlMocks.add([
      ...detail(id, role),
      controls(role, true),
      identity(role),
    ]);
    const response = await page.goto(`/recipe/${id}`);
    expect(response.status()).toBe(200);
    await expectHeader(page, role);
    await expect(page.getByRole("heading", { level: 1 })).toHaveText(
      recipes[0].name,
    );
    await expect(page.locator('[itemprop="recipeIngredient"]')).toHaveText([
      "200 g Milchreis",
      "500 ml Milch",
      "Salz",
      "(optional) Zimt",
    ]);
    await expect(page.locator('[itemprop="recipeInstructions"] p')).toHaveText([
      "Milchreis und Milch langsam aufkochen.",
      "Unter Rühren garen und mit Salz abschmecken.",
    ]);
    await expect(page.locator("main img, main rating-component")).toHaveCount(
      0,
    );
    await expect(page.locator("#recipe-tags .recipe-tag")).toHaveCount(0);
    await expect(
      page.getByRole("heading", { name: "Inspirationen", exact: true }),
    ).toHaveCount(0);
    await expect(page.locator("#recipe-tags [data-tag-feedback]")).toHaveText(
      "Tags konnten nicht aktualisiert werden.",
    );
    await expect(
      page.getByRole("button", { name: "Erneut laden", exact: true }),
    ).toBeVisible();
    const similar = page.locator("#similar-recipes");
    await similar.scrollIntoViewIfNeeded();
    await expect(similar.getByRole("alert")).toHaveText(
      "Ähnliche Rezepte konnten nicht geladen werden.",
    );
    await expect(
      similar.getByRole("button", { name: "Erneut versuchen", exact: true }),
    ).toBeVisible();
    await expect(page.locator("main [aria-busy='true']")).toHaveCount(0);
    await expect(page.locator(".htmx-settling")).toHaveCount(0);
    const updatedAt = page.getByText(/^Zuletzt aktualisiert: /);
    await expect(updatedAt).toBeVisible();
    await updatedAt.evaluate((element) => {
      element.textContent = "Zuletzt aktualisiert: gerade eben";
    });
    await expect(page).toHaveScreenshot(
      await screenshot(page, role, "degraded-recipe.png"),
      {
        fullPage: true,
      },
    );
  });
}
