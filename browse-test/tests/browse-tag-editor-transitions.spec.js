import { randomUUID } from "node:crypto";
import { devices } from "@playwright/test";
import { expect, test } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments, recipeInspirations } from "./detail-mocks.js";
import { searchResults } from "./browse-search.helpers.js";
import {
  assignments,
  inventory,
  addTag,
  removeTag,
} from "./tag-editor.helpers.js";

for (const device of ["desktop", "mobile"]) {
  test.describe(device, () => {
    test.use({
      viewport: { width: 1280, height: 900 },
      reducedMotion: "no-preference",
    });
    if (device === "mobile") {
      const mobile = devices["Pixel 7"];
      test.use({
        userAgent: mobile.userAgent,
        deviceScaleFactor: mobile.deviceScaleFactor,
        isMobile: mobile.isMobile,
        hasTouch: mobile.hasTouch,
        viewport: { width: 390, height: 844 },
      });
    }

    test("tag changes animate without lifting recipe images or ratings", async ({
      page,
      graphqlMocks,
    }) => {
      const id = randomUUID();
      const relatedId = randomUUID();
      const tag = {
        id: "animation",
        category: "CUISINE",
        name: "E2E Animation",
      };
      const url =
        "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='300' height='225'%3E%3C/svg%3E";
      const recipe = recipeById(id, []);
      recipe.response.data.recipe.image = { url, thumbUrl: url };
      recipe.response.data.recipe.images = [{ id: "source-image", url }];
      const card = searchResults("*", 1, 1, [relatedId]).response.data
        .searchRecipes.recipes[0];
      card.image = { url, thumbUrl: url };
      card.rating = { recipeId: relatedId, average: 5, count: 1 };
      const fragments = detailFragments(id);
      fragments[0] = assignments(id);
      fragments[1] = controls("owner", true);
      await graphqlMocks.add([
        identity("owner"),
        recipe,
        ...fragments,
        recipeInspirations(id),
        {
          operationName: "SimilarRecipeIds",
          variables: { recipeId: id },
          response: { data: { similarRecipeIds: [relatedId] } },
        },
        {
          operationName: "SimilarRecipeCard",
          variables: { id: relatedId },
          response: { data: { recipe: card } },
        },
        assignments(id),
        assignments(id),
        inventory([tag]),
        assignments(id),
        inventory([tag]),
        assignments(id),
        inventory([tag]),
        addTag(id, tag.id),
        assignments(id, [tag]),
        assignments(id, [tag]),
        removeTag(id, tag.id),
        assignments(id),
      ]);
      await page.addInitScript(() => {
        window.tagTransitions = [];
        const start = document.startViewTransition.bind(document);
        document.startViewTransition = (...args) => {
          const transition = start(...args);
          const run = {};
          window.tagTransitions.push(run);
          transition.ready.then(() => {
            run.types = [...transition.types];
            run.tagNames = [
              ...document.querySelectorAll("dialog form[data-tag-mutation]"),
            ].map((form) => getComputedStyle(form).viewTransitionName);
            run.otherNames = [
              ...document.querySelectorAll(".recipe-image, .recipe-rating"),
            ].map((element) => getComputedStyle(element).viewTransitionName);
            run.tileImageNames = [
              ...document.querySelectorAll(
                "#similar-recipes recipe-tile-component img",
              ),
            ].map((element) => getComputedStyle(element).viewTransitionName);
            run.tileRatingNames = [
              ...document.querySelectorAll(
                '#similar-recipes recipe-tile-component a[slot="rating"]',
              ),
            ].map((element) => getComputedStyle(element).viewTransitionName);
          });
          transition.finished.then(() => {
            run.finished = true;
          });
          return transition;
        };
      });
      const lazy = Promise.all(
        ["inspirations", "similar"].map((suffix) =>
          page.waitForResponse(
            (response) =>
              new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
          ),
        ),
      );
      await page.goto(`/recipe/${id}`);
      await page.locator("#similar-recipes").scrollIntoViewIfNeeded();
      for (const response of await lazy) expect(response.ok()).toBeTruthy();
      const tile = page.locator(
        `#similar-recipes [data-recipe-id="${relatedId}"]`,
      );
      const thumbnail = tile.locator('a[slot="image"] img');
      await expect(thumbnail).toBeVisible();
      await thumbnail.evaluate((image) => image.decode());
      await expect(thumbnail).toHaveCSS(
        "view-transition-name",
        /^recipe-image-/,
      );
      await expect(tile.locator('a[slot="rating"]')).toHaveCSS(
        "view-transition-name",
        /^recipe-rating-/,
      );
      await page.getByRole("button", { name: "Tags bearbeiten" }).click();
      await expect(page.locator("#recipe-tag-options li").first()).toHaveCSS(
        "list-style-type",
        "none",
      );
      await expect
        .poll(() =>
          page.evaluate(() =>
            window.tagTransitions.every((transition) => transition.finished),
          ),
        )
        .toBe(true);
      await page.evaluate(() => (window.tagTransitions = []));
      await page.getByRole("searchbox", { name: "Tag suchen" }).fill(tag.name);
      await expect
        .poll(() => page.evaluate(() => window.tagTransitions[0]?.finished))
        .toBe(true);
      const searchTransition = await page.evaluate(
        () => window.tagTransitions[0],
      );
      expect(searchTransition.types).toEqual(["tag-search"]);
      expect(
        searchTransition.tagNames.some((name) =>
          name.startsWith("recipe-tag-option-"),
        ),
      ).toBe(true);
      expect(searchTransition.otherNames.length).toBeGreaterThan(0);
      expect(searchTransition.otherNames.every((name) => name === "none")).toBe(
        true,
      );
      for (const names of [
        searchTransition.tileImageNames,
        searchTransition.tileRatingNames,
      ]) {
        expect(names.length).toBeGreaterThan(0);
        expect(names.every((name) => name === "none")).toBe(true);
      }
      // Isolate edit transitions from their automatic options refresh.
      await page.evaluate(() => {
        document.addEventListener("htmx:beforeRequest", (event) => {
          if (event.target.id === "recipe-tag-search") event.preventDefault();
        });
      });
      await page
        .locator("#recipe-tag-options")
        .getByRole("button", { name: tag.name, exact: true })
        .click();
      await expect(
        page.getByRole("button", { name: `${tag.name} entfernen` }),
      ).toBeVisible();
      await expect
        .poll(() => page.evaluate(() => window.tagTransitions[1]?.finished))
        .toBe(true);
      const transition = await page.evaluate(() => window.tagTransitions[1]);
      expect(transition.types).toEqual(["tag-edit"]);
      expect(
        transition.tagNames.some(
          (name) =>
            name.startsWith("recipe-tag-") &&
            !name.startsWith("recipe-tag-option-"),
        ),
      ).toBe(true);
      expect(transition.otherNames.length).toBeGreaterThan(0);
      expect(transition.otherNames.every((name) => name === "none")).toBe(true);
      for (const names of [
        transition.tileImageNames,
        transition.tileRatingNames,
      ]) {
        expect(names.length).toBeGreaterThan(0);
        expect(names.every((name) => name === "none")).toBe(true);
      }
      await page.getByRole("button", { name: `${tag.name} entfernen` }).click();
      await expect(
        page.getByRole("button", { name: `${tag.name} entfernen` }),
      ).toHaveCount(0);
      await expect
        .poll(() => page.evaluate(() => window.tagTransitions[2]?.finished))
        .toBe(true);
    });
  });
}
