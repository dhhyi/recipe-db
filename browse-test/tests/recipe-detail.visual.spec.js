import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { detailLazy } from "./detail-mocks.js";
import {
  visualRecipes,
  visualRecipeById,
  visualDetailFragments,
} from "./visual.helpers.js";
import { expectHeader, screenshot } from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: recipe detail`, async ({ page, graphqlMocks }) => {
    const id = randomUUID();
    const aggregate = { recipeId: id, average: 4, count: 2 };
    const recipe = visualRecipeById(id);
    recipe.response.data.recipe.rating = aggregate;
    await graphqlMocks.add([
      recipe,
      ...visualDetailFragments(id, role, {
        ...aggregate,
        myRating: role === "owner" ? 5 : 3,
      }),
      ...detailLazy(id),
    ]);
    await page.goto(`/recipe/${id}`);
    await expectHeader(page, role);
    const updatedAt = page.getByText(
      /^Zuletzt aktualisiert: (gerade eben|vor .+|in diesem Jahr|letztes Jahr)$/,
    );
    await expect(updatedAt).toBeVisible();
    for (const name of ["Bearbeiten", "Tags bearbeiten"]) {
      await expect(page.getByRole("button", { name, exact: true })).toHaveCount(
        role === "owner" ? 1 : 0,
      );
    }
    await expect(
      page.getByRole("heading", { name: "Zubereitung", exact: true }),
    ).toBeVisible();
    await expect(
      page.locator("#recipe-tags .recipe-tags-detail > div > .recipe-tag"),
    ).toHaveCount(3);
    const rating = page.locator("main rating-component");
    await expect(rating).toHaveCount(1);
    await expect(rating).toHaveAttribute("rating", "4");
    await expect(rating).toHaveAttribute("count", "2");
    if (role === "anonymous") {
      await expect(rating).not.toHaveAttribute("hx-post");
      await expect(page.getByText("Zum Bewerten bitte")).toHaveCount(0);
    } else {
      await expect(rating).toHaveAttribute(
        "my-rating",
        role === "owner" ? "5" : "3",
      );
      await expect(rating.locator(".own-rating")).toHaveCount(5);
    }
    await page
      .getByRole("img", { name: visualRecipes[0].name, exact: true })
      .evaluate((image) => image.decode());
    await page
      .getByRole("link", { name: "Zur Startseite" })
      .scrollIntoViewIfNeeded();
    await expect(
      page.locator("main [aria-busy='true']:not(dialog:not([open]) *)"),
    ).toHaveCount(0);
    await updatedAt.evaluate((element) => {
      element.textContent = "Zuletzt aktualisiert: gerade eben";
    });
    await page.getByRole("heading", { level: 1 }).scrollIntoViewIfNeeded();
    await expect(page).toHaveScreenshot(
      await screenshot(page, role, "recipe.png"),
      { fullPage: true },
    );
  });
}
