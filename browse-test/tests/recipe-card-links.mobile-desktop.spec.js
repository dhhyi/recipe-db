import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";
import { tagCategory } from "./tag-category-mocks.js";

test.use({ reducedMotion: "reduce" });

test("recipe card title, image, and rating navigate without changing link styling", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const name = `Recipe ${id}`;
  const listing = searchResults(name, 1, 1, [id]);
  const card = listing.response.data.searchRecipes.recipes[0];
  const url =
    "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='300' height='225'%3E%3C/svg%3E";
  card.image = { url, thumbUrl: url };
  card.rating = { recipeId: id, average: 5, count: 1 };
  card.tags = [
    { id: "card-tag", category: tagCategory("course"), name: "Milchreis" },
  ];
  const services = browseServices();
  services.response.data.ratingsOnline = true;
  const recipe = recipeById(id, []);
  recipe.response.data.recipe.image = card.image;
  recipe.response.data.recipe.images = [{ id: "image", url }];
  await graphqlMocks.add([
    ...Array.from({ length: 3 }, () => [
      services,
      listing,
      controls("owner"),
      identity("owner"),
      recipe,
      identity("owner"),
      ...detailFragments(id),
      ...detailLazy(id),
    ]).flat(),
  ]);
  for (const slot of ["title", "image", "rating"]) {
    await page.goto(`/?q=${encodeURIComponent(name)}`);
    const tile = page.locator(`[data-recipe-id="${id}"]`);
    const link = tile.locator(`a[slot="${slot}"]`);
    await expect(link).toBeVisible();
    if (slot === "image") {
      await link.locator("img").evaluate((image) => image.decode());
    } else {
      await link.hover();
      await expect(link).toHaveCSS("text-decoration-line", "none");
      await page.mouse.move(0, 0);
      await link.focus();
      await expect(link).toBeFocused();
      await expect(link).toHaveCSS("text-decoration-line", "none");
    }
    if (slot === "title") {
      const tagLink = tile.locator("a[data-recipe-tag]").first();
      await tagLink.hover();
      await expect(tagLink).toHaveCSS("text-decoration-line", "underline");
      await page.mouse.move(0, 0);
      await tagLink.focus();
      await expect(tagLink).toBeFocused();
      await expect(tagLink).toHaveCSS("text-decoration-line", "underline");
    }
    const lazy = Promise.all(
      ["inspirations", "similar"].map((suffix) =>
        page.waitForResponse(
          (response) =>
            new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
        ),
      ),
    );
    await link.click();
    await expect(page).toHaveURL(`/recipe/${id}`);
    await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
    for (const response of await lazy) expect(response.ok()).toBeTruthy();
  }
});
