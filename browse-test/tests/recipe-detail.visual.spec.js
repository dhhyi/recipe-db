import { randomUUID } from "node:crypto";
import { readFile } from "node:fs/promises";
import { expect, test } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import { visualRecipes } from "./visual.helpers.js";
import {
  controls,
  expectHeader,
  identity,
  screenshot,
} from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

const imageBytes = await readFile(
  new URL("./assets/milchreis.png", import.meta.url),
);
const imageURL = `data:image/png;base64,${imageBytes.toString("base64")}`;

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: recipe detail`, async ({ page, graphqlMocks }) => {
    const id = randomUUID();
    const canRate = role !== "anonymous";
    const aggregate = { recipeId: id, average: 4, count: 2 };
    const recipe = recipeById(id, []);
    Object.assign(recipe.response.data.recipe, visualRecipes[0], {
      id,
      method:
        "Milchreis und Milch langsam aufkochen.\n\nUnter Rühren garen und mit Salz abschmecken.",
      ingredients: [
        { amount: "200", unit: "g", name: "Milchreis", optional: null },
        { amount: "500", unit: "ml", name: "Milch", optional: null },
        { amount: null, unit: null, name: "Salz", optional: null },
        { amount: null, unit: null, name: "Zimt", optional: true },
      ],
      image: { url: imageURL, thumbUrl: visualRecipes[0].image.thumbUrl },
      images: [{ id: "visual-image", url: imageURL }],
      rating: aggregate,
    });
    const fragments = detailFragments(id);
    fragments[0].response.data.myCapabilities = {
      role,
      canManageRecipes: role === "owner",
    };
    fragments[0].response.data.recipe.tags = visualRecipes[0].tags;
    fragments[1] = controls(role, true);
    fragments[1].response.data.imagesOnline = true;
    fragments[2].response.data.myCapabilities = { role, canRate };
    fragments[2].response.data.rating = aggregate;
    await graphqlMocks.add([
      recipe,
      identity(role),
      ...fragments,
      ...(canRate
        ? [
            {
              operationName: "RecipeRating",
              variables: { id },
              response: {
                data: {
                  myCapabilities: { role, canRate },
                  recipe: {
                    id,
                    rating: {
                      ...aggregate,
                      myRating: role === "owner" ? 5 : 3,
                    },
                  },
                },
              },
            },
          ]
        : []),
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
