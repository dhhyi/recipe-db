import { expect, test } from "./graphql-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";
import { visualRecipes } from "./visual.helpers.js";
import {
  controls,
  expectHeader,
  identity,
  screenshot,
} from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: single-tag search`, async ({ page, graphqlMocks }) => {
    const recipe = visualRecipes[0];
    const tag = recipe.tags[0];
    const filterBy = `tag_ids:="${tag.id}"`;
    const listing = searchResults("*", 1, 1, []);
    listing.variables.options.filter_by = filterBy;
    listing.variables.tagId = tag.id;
    listing.variables.includeTag = true;
    listing.response.data.tag = tag;
    const { image, ...hit } = recipe;
    listing.response.data.searchRecipes.hits = [
      { ...hit, thumbnailUrl: image?.thumbUrl ?? null },
    ];
    const services = browseServices();
    services.response.data.ratingsOnline = true;
    await graphqlMocks.add([services, listing, controls(role), identity(role)]);
    const searchURL = new URL("/", "http://traefik");
    searchURL.searchParams.set("filter_by", filterBy);
    await page.goto(searchURL.pathname + searchURL.search);
    await expectHeader(page, role);
    await expect(page.getByRole("heading", { level: 1 })).toHaveText(
      `Suchergebnisse für Tag „${tag.name}“`,
    );
    await expect(page.locator("#browse-query")).toHaveValue("");
    const tile = page.locator(`[data-recipe-id="${recipe.id}"]`);
    await expect(tile).toBeVisible();
    await page.evaluate(() =>
      customElements.whenDefined("recipe-tile-component"),
    );
    await tile
      .getByRole("img", { name: recipe.name, exact: true })
      .evaluate((image) => image.decode());
    await expect(tile.locator(".fallback-image")).toBeHidden();
    await expect(page.locator("[data-add-recipe]")).toHaveCount(
      role === "owner" ? 1 : 0,
    );
    if (role === "owner") {
      await expect(
        page.getByRole("button", { name: "Rezept hinzufügen", exact: true }),
      ).toBeVisible();
    }
    await page.locator("#browse-heading").scrollIntoViewIfNeeded();
    await expect(page).toHaveScreenshot(
      await screenshot(page, role, "tag-search.png"),
      { fullPage: true },
    );
  });
}
