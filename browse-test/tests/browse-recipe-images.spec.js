import { randomUUID } from "node:crypto";
import { devices } from "@playwright/test";
import { expect, test } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";

for (const device of ["desktop", "mobile"]) {
  test.describe(device, () => {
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
    for (const image of ["missing", "failed"]) {
      test(`${image} recipe image remains clickable through the title overlay`, async ({
        page,
        graphqlMocks,
      }) => {
        const id = randomUUID();
        const result = searchResults("image", 1, 1, [id]);
        if (image === "failed") {
          result.response.data.searchRecipes.recipes[0].image = {
            url: "/missing-recipe-image.png",
            thumbUrl: "/missing-recipe-image.png",
          };
          await page.route("**/missing-recipe-image.png", (route) =>
            route.abort("failed"),
          );
        }
        await graphqlMocks.add([
          browseServices(),
          result,
          controls("owner"),
          identity("owner"),
          identity("owner"),
          recipeById(id, []),
          ...detailFragments(id),
          ...detailLazy(id),
        ]);
        const failedImage =
          image === "failed"
            ? page.waitForEvent(
                "requestfailed",
                (request) =>
                  new URL(request.url()).pathname ===
                  "/missing-recipe-image.png",
              )
            : null;
        await page.goto("/?q=image");
        const fallback = page.locator(
          `[data-recipe-id="${id}"] .fallback-image`,
        );
        await expect(fallback).toBeVisible();
        if (failedImage) await failedImage;
        await expect
          .poll(() =>
            fallback.evaluate((element) => element.decode().then(() => true)),
          )
          .toBe(true);
        await fallback.scrollIntoViewIfNeeded();
        await expect(page.locator(".htmx-settling")).toHaveCount(0);
        const box = await fallback.boundingBox();
        expect(box).not.toBeNull();
        const similarResponse = page.waitForResponse(
          (response) =>
            new URL(response.url()).pathname === `/recipe/${id}/similar`,
        );
        const inspirationResponse = page.waitForResponse(
          (response) =>
            new URL(response.url()).pathname === `/recipe/${id}/inspirations`,
        );
        await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
        await expect(page).toHaveURL(new RegExp(`/recipe/${id}$`));
        await page.evaluate(() =>
          window.scrollTo(0, document.body.scrollHeight),
        );
        expect((await similarResponse).ok()).toBeTruthy();
        expect((await inspirationResponse).ok()).toBeTruthy();
      });
    }
  });
}
