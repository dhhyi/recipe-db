import { expect, test } from "./graphql-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";
import { visualRecipes as recipes } from "./visual.helpers.js";
import {
  controls,
  expectHeader,
  identity,
  screenshot,
} from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: recipe overview`, async ({ page, graphqlMocks }) => {
    const sortBy = "created_at:desc,recipe_id_sort:asc";
    const services = browseServices();
    services.response.data.ratingsOnline = true;
    const listing = searchResults("E2E Milchreis", 1, 12, [], sortBy);
    listing.response.data.searchRecipes.hits = recipes
      .toReversed()
      .map(({ image, ...recipe }) => ({
        ...recipe,
        thumbnailUrl: image?.thumbUrl ?? null,
      }));
    await graphqlMocks.add([services, listing, controls(role), identity(role)]);
    await page.goto(
      `/?q=${encodeURIComponent(recipes[0].name)}&sort_by=${encodeURIComponent(sortBy)}`,
    );
    await expectHeader(page, role);
    await page.evaluate(() =>
      customElements.whenDefined("recipe-tile-component"),
    );
    for (const recipe of recipes) {
      const tile = page.locator(`[data-recipe-id="${recipe.id}"]`);
      await expect(tile).toBeVisible();
      await tile.scrollIntoViewIfNeeded();
      await tile
        .getByRole("img", { name: recipe.name, exact: true })
        .evaluate((image) => image.decode());
      await expect(tile.locator(".fallback-image")).toBeHidden();
      await expect(tile.locator("rating-component")).toHaveCSS(
        "color",
        "rgb(255, 255, 255)",
      );
    }
    await expect(
      page.locator(
        `[data-recipe-id="${recipes[0].id}"] [data-recipe-tag]:visible`,
      ),
    ).not.toHaveCount(0);
    await expect(page.getByRole("heading", { level: 1 })).toHaveText(
      "12 Rezepte für 'E2E Milchreis'",
    );
    await expect(page.locator("[data-add-recipe]")).toHaveCount(
      role === "owner" ? 1 : 0,
    );
    await page.getByRole("heading", { level: 1 }).scrollIntoViewIfNeeded();
    await page
      .locator("header-component")
      .evaluate((header) => header.setAttribute("auth-enabled", ""));
    await expectHeader(page, role);
    await expect(page).toHaveScreenshot(
      await screenshot(page, role, "overview.png"),
      { fullPage: true },
    );
    await expectHeader(page, role);
  });
}
