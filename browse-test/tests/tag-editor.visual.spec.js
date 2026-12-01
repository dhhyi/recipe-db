import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import {
  controls,
  expectHeader,
  identity,
  screenshot,
} from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import {
  visualRecipes,
  visualRecipeById,
  visualTags,
} from "./visual.helpers.js";
import { assignments, inventory, openTagDialog } from "./tag-editor.helpers.js";

test.use({ reducedMotion: "reduce" });

test("owner: recipe tag editor", async ({ page, graphqlMocks }) => {
  const id = randomUUID();
  const tags = visualRecipes[0].tags;
  const fragments = detailFragments(id);
  fragments[0] = assignments(id, tags);
  fragments[1] = controls("owner", true);
  fragments[1].response.data.imagesOnline = true;
  fragments[2].response.data.myCapabilities = { role: "owner", canRate: true };
  await graphqlMocks.add([
    visualRecipeById(id),
    identity("owner"),
    ...fragments,
    {
      operationName: "RecipeRating",
      variables: { id },
      response: {
        data: {
          myCapabilities: { role: "owner", canRate: true },
          recipe: {
            id,
            rating: { recipeId: id, average: 0, count: 0, myRating: null },
          },
        },
      },
    },
    ...detailLazy(id),
    assignments(id, tags),
    assignments(id, tags),
    inventory(visualTags),
  ]);
  await page.goto(`/recipe/${id}`);
  await expectHeader(page, "owner");
  await page
    .getByRole("img", { name: visualRecipes[0].name, exact: true })
    .evaluate((image) => image.decode());
  await page
    .getByRole("link", { name: "Zur Startseite" })
    .scrollIntoViewIfNeeded();
  await expect(
    page.locator("main [aria-busy='true']:not(dialog:not([open]) *)"),
  ).toHaveCount(0);
  const dialog = await openTagDialog(page);
  await expect(
    dialog.getByRole("searchbox", { name: "Tag suchen", exact: true }),
  ).toBeVisible();
  await expect(
    page.getByRole("button", { name: "Fertig", exact: true }),
  ).toHaveCount(0);
  await expect(dialog.locator("[data-tag-remove]")).toHaveCount(3);
  await expect(dialog.locator("details")).toHaveCount(0);
  await expect(dialog.locator("#recipe-tag-options > ul")).toHaveAttribute(
    "data-query",
    "",
  );
  await expect(
    dialog.locator("#recipe-tag-options fieldset, #recipe-tag-options legend"),
  ).toHaveCount(0);
  const pill = dialog.locator(".recipe-tag").first();
  const editHeight = (await pill.boundingBox()).height;
  expect(
    (await pill.getByRole("button").boundingBox()).height,
  ).toBeLessThanOrEqual(editHeight);
  await expect(dialog.locator("[aria-busy='true']")).toHaveCount(0);
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await page.getByText(/^Zuletzt aktualisiert:/).evaluate((element) => {
    element.textContent = "Zuletzt aktualisiert: gerade eben";
  });
  await expect(page).toHaveScreenshot(
    await screenshot(page, "owner", "tag-editor.png"),
    { fullPage: false, maxDiffPixelRatio: 0.02 },
  );
});
