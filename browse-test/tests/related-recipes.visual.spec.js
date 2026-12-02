import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { expectHeader, screenshot } from "./degraded.helpers.js";
import { detailLazy } from "./detail-mocks.js";
import {
  visualRecipes,
  visualImages,
  visualRecipeById,
  visualDetailFragments,
} from "./visual.helpers.js";

test.use({ reducedMotion: "reduce" });

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: recipe detail expands three related recipes to five`, async ({
    page,
    graphqlMocks,
  }) => {
    const id = randomUUID();
    const names = [
      "E2E Milchreis mit Zimt",
      "E2E Milchreis mit Beeren",
      "E2E Milchreis mit Apfel",
      "E2E Milchreis mit Vanille",
      "E2E Milchreis mit Kirschen",
    ];
    const matches = Array.from({ length: 5 }, () => randomUUID())
      .sort()
      .map((id, index) => ({
        ...visualRecipes[0],
        id,
        name: names[index],
        image: visualImages[index % 2],
        rating: { recipeId: id, average: 0, count: 0 },
      }));
    const lazy = detailLazy(id);
    lazy[1].response.data.similarRecipeIds = matches.map((recipe) => recipe.id);
    await graphqlMocks.add([
      visualRecipeById(id),
      ...visualDetailFragments(id, role),
      ...lazy,
      ...matches.map((recipe) => ({
        operationName: "SimilarRecipeCard",
        variables: { id: recipe.id },
        response: { data: { recipe } },
      })),
    ]);
    await page.goto(`/recipe/${id}`);
    await expectHeader(page, role);
    await expect(page.getByRole("heading", { level: 1 })).toHaveText(
      visualRecipes[0].name,
    );
    await expect(
      page.locator("#recipe-tags .recipe-tags-detail > div > .recipe-tag"),
    ).toHaveCount(3);
    const editButton = page.getByRole("button", {
      name: "Bearbeiten",
      exact: true,
    });
    if (role === "owner") {
      await expect(editButton).toBeVisible();
    } else {
      await expect(editButton).toHaveCount(0);
    }
    await page
      .getByRole("img", { name: visualRecipes[0].name, exact: true })
      .evaluate((image) => image.decode());
    await page.getByText(/^Zuletzt aktualisiert:/).evaluate((element) => {
      element.textContent = "Zuletzt aktualisiert: gerade eben";
    });
    const section = page.locator("#similar-recipes");
    await section.scrollIntoViewIfNeeded();
    const cards = section.locator("recipe-tile-component[data-recipe-id]");
    const button = section.getByRole("button", {
      name: "Mehr anzeigen",
      exact: true,
    });
    await expect(cards).toHaveCount(3);
    await expect(button).toBeVisible();
    await expect(section.locator('input[name="remainingId"]')).toHaveCount(2);
    const url = page.url();
    for (const count of [3, 5]) {
      if (count === 5) {
        while (await button.count()) {
          const previousCount = await cards.count();
          await button.scrollIntoViewIfNeeded();
          await button.click();
          await expect(cards).toHaveCount(Math.min(previousCount + 3, 5));
          await expect(page).toHaveURL(url);
        }
        await expect(button).toHaveCount(0);
        await expect(section.locator("form")).toHaveCount(0);
      }
      await expect(cards).toHaveCount(count);
      expect(
        await cards.evaluateAll((elements) =>
          elements.map((element) => element.dataset.recipeId),
        ),
      ).toEqual(matches.slice(0, count).map((recipe) => recipe.id));
      await page.evaluate(() =>
        customElements.whenDefined("recipe-tile-component"),
      );
      for (const recipe of matches.slice(0, count)) {
        const card = section.locator(`[data-recipe-id="${recipe.id}"]`);
        await card.scrollIntoViewIfNeeded();
        await card
          .getByRole("img", { name: recipe.name, exact: true })
          .evaluate((image) => image.decode());
        await expect(card.locator("[data-recipe-tag]:visible")).not.toHaveCount(
          0,
        );
      }
      await expect(
        page.locator("main [aria-busy='true']:not(dialog:not([open]) *)"),
      ).toHaveCount(0);
      await expect(page.locator(".htmx-settling")).toHaveCount(0);
      await expect(page).toHaveScreenshot(
        await screenshot(page, role, `recipe-related-${count}.png`),
        { fullPage: true },
      );
    }
  });
}
