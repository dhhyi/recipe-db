import { readFile } from "node:fs/promises";
import { expect, test } from "./graphql-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";
import {
  controls,
  expectHeader,
  identity,
  screenshot,
} from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

const tags = [
  { category: "CUISINE", name: "Deutsch" },
  { category: "CUISINE", name: "Italienisch" },
  { category: "CUISINE", name: "Mediterran" },
  { category: "DIETARY_STYLE", name: "Vegetarisch" },
  { category: "DIETARY_STYLE", name: "Vegan" },
  { category: "COURSE", name: "Dessert" },
  { category: "COURSE", name: "Suppe" },
  { category: "COURSE", name: "Hauptgericht" },
].map((tag, index) => ({ id: `visual-tag-${index}`, ...tag }));

// Preserve the seeded E2E fixtures and processed thumbnail pixels.
const tagIndices = [
  [2, 4, 7],
  [0, 1, 2, 4, 5, 6, 7],
  [0, 5],
  [0, 1, 2, 3, 4, 5, 6, 7],
  [1, 2, 3, 4, 6, 7],
  [0, 1, 2, 3, 4, 5],
  [3, 5, 6],
  [0, 1, 2, 3, 6],
  [],
  [1, 4],
  [3, 6, 7],
  [1, 2, 3, 4, 5, 7],
];
const thumbnails = await Promise.all(
  ["milchreis", "image-b"].map(async (name) => {
    const bytes = await readFile(
      new URL(`./assets/${name}-thumb.png`, import.meta.url),
    );
    return `data:image/png;base64,${bytes.toString("base64")}`;
  }),
);
const recipes = tagIndices.map((assigned, index) => {
  const id = `overview-${index + 1}`;
  const url = thumbnails[index % 2];
  return {
    id,
    name:
      index === 0
        ? "E2E Milchreis"
        : `E2E Milchreis ${String(index + 1).padStart(2, "0")}`,
    tags: assigned.map((index) => tags[index]),
    image: { url, thumbUrl: url },
    rating: { recipeId: id, average: 0, count: 0 },
  };
});

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: recipe overview`, async ({ page, graphqlMocks }) => {
    const sortBy = "created_at:desc,recipe_id_sort:asc";
    const services = browseServices();
    services.response.data.ratingsOnline = true;
    const listing = searchResults("E2E Milchreis", 1, 12, [], sortBy);
    listing.response.data.searchRecipes.recipes = recipes.toReversed();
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
