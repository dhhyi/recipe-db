import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { identity, screenshot } from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import { visualImages, visualRecipeById } from "./visual.helpers.js";

test.use({ reducedMotion: "reduce" });

test("anonymous: ordered recipe carousel initial and next image", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const recipe = visualRecipeById(id);
  recipe.response.data.recipe.tags = [];
  recipe.response.data.recipe.image = visualImages[1];
  recipe.response.data.recipe.images = [1, 0].map((index) => ({
    id: `carousel-${index}`,
    url: visualImages[index].url,
  }));
  await graphqlMocks.add([
    recipe,
    identity("anonymous"),
    ...detailFragments(id),
    ...detailLazy(id),
  ]);
  const lazy = Promise.all(
    ["inspirations", "similar"].map((suffix) =>
      page.waitForResponse(
        (response) =>
          new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
      ),
    ),
  );
  await page.goto(`/recipe/${id}`);
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  for (const response of await lazy) expect(response.ok()).toBeTruthy();
  await page.getByText(/^Zuletzt aktualisiert:/).evaluate((element) => {
    element.textContent = "Zuletzt aktualisiert: gerade eben";
  });
  const carousel = page.locator("recipe-image-carousel");
  const region = carousel.getByRole("region", {
    name: "Rezeptbilder",
    exact: true,
  });
  await expect(carousel).toHaveAttribute("data-enhanced", "true");
  await expect(carousel.locator(".swiper-slide")).toHaveCount(2);
  await region
    .locator(".swiper-slide-active img")
    .evaluate((image) => image.decode());
  await expect(page).toHaveScreenshot(
    await screenshot(page, "anonymous", "recipe-carousel.png"),
    { fullPage: false },
  );
  await carousel
    .getByRole("button", { name: "Nächstes Bild", exact: true })
    .click();
  await region
    .locator(".swiper-slide-active img")
    .evaluate((image) => image.decode());
  await expect(page).toHaveScreenshot(
    await screenshot(page, "anonymous", "recipe-carousel-next.png"),
    { fullPage: false },
  );
});
