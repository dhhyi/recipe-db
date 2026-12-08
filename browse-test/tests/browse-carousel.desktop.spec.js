import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { detailFragments, detailLazy, recipeControls } from "./detail-mocks.js";
import {
  browseIdentity,
  recipeById,
  expectCarouselReady,
  setupCarousel,
} from "./carousel.helpers.js";

test("carousel follows collection order and stays local", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const images = [
    { id: "first-image", url: "/images/first.png" },
    { id: "second-image", url: "/images/second.png" },
  ];
  await setupCarousel(page, graphqlMocks, id, images);
  const carousel = page.locator("recipe-image-carousel");
  await expectCarouselReady(carousel);
  const region = page.getByRole("region", { name: "Rezeptbilder" });
  await expect(region).toHaveCount(1);
  await expect(carousel.locator(".swiper-slide")).toHaveCount(2);
  await expect(carousel.locator(".swiper-pagination-bullet")).toHaveCount(2);
  expect(
    await carousel
      .locator(".swiper-slide img")
      .evaluateAll((elements) =>
        elements.map((image) => image.dataset.imageId),
      ),
  ).toEqual(images.map((image) => image.id));

  const previous = carousel.getByRole("button", { name: "Vorheriges Bild" });
  const next = carousel.getByRole("button", { name: "Nächstes Bild" });
  const active = carousel.locator(".swiper-slide-active img");
  await expect(previous).toBeDisabled();
  await next.click();
  await expect(active).toHaveAttribute("data-image-id", "second-image");
  await expect(previous).toBeEnabled();
  await expect(next).toBeDisabled();
  await expect(
    carousel.locator(".swiper-pagination-bullet").nth(1),
  ).toHaveAttribute("aria-current", "true");
  await carousel.locator(".swiper-pagination-bullet").nth(0).click();
  await expect(active).toHaveAttribute("data-image-id", "first-image");
  await expect(
    carousel.locator(".swiper-pagination-bullet").nth(0),
  ).toHaveAttribute("aria-current", "true");

  await next.focus();
  await page.keyboard.press("ArrowRight");
  await expect(active).toHaveAttribute("data-image-id", "second-image");
  await expect(previous).toBeFocused();
  await page.getByRole("link", { name: "Zur Startseite" }).focus();
  await page.keyboard.press("ArrowLeft");
  await expect(active).toHaveAttribute("data-image-id", "second-image");

  await previous.click();
  const box = await carousel.locator(".swiper").boundingBox();
  await page.mouse.move(box.x + box.width * 0.85, box.y + box.height / 2);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width * 0.15, box.y + box.height / 2, {
    steps: 8,
  });
  await page.mouse.up();
  await expect(active).toHaveAttribute("data-image-id", "second-image");
  const footprint = await carousel.boundingBox();
  expect(footprint.width).toBeLessThanOrEqual(650);
  expect(Math.abs(footprint.width / footprint.height - 4 / 3)).toBeLessThan(
    0.02,
  );
});

test("failed carousel images keep their position and use the design fallback", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const images = [
    { id: "failed-image", url: "/missing-carousel-first.png" },
    { id: "available-image", url: "/images/second.png" },
  ];
  await page.route("**/missing-carousel-first.png", (route) =>
    route.fulfill({ status: 404, contentType: "image/png", body: "" }),
  );
  await setupCarousel(page, graphqlMocks, id, images);

  const carousel = page.getByRole("region", { name: "Rezeptbilder" });
  await expect(
    carousel.locator('[data-image-id="failed-image"]'),
  ).toHaveAttribute("src", /image-not-available/);
  await expect(carousel.locator(".swiper-slide")).toHaveCount(2);
  await expect(carousel.locator(".swiper-pagination-bullet")).toHaveCount(2);
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "available-image",
  );
});

test("carousel survives swaps, reinsertion, and history restoration", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const images = [
    { id: "first-image", url: "/images/first.png" },
    { id: "second-image", url: "/images/second.png" },
  ];
  await setupCarousel(page, graphqlMocks, id, images);

  let carousel = page.locator("recipe-image-carousel");
  await expectCarouselReady(carousel);
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "second-image",
  );

  await graphqlMocks.add([recipeControls()]);
  const fragment = await page.evaluate(async (recipeId) => {
    const target = document.createElement("div");
    target.id = "carousel-unrelated-fragment";
    target.innerHTML = "<span>before</span>";
    document.querySelector("main").append(target);
    await htmx.ajax("GET", `/recipe/${recipeId}/controls`, {
      target: "#carousel-unrelated-fragment",
      swap: "innerHTML",
    });
    return target.innerHTML;
  }, id);
  expect(fragment).not.toContain("before");
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "second-image",
  );

  await page.evaluate(() => {
    const element = document.querySelector("recipe-image-carousel");
    const parent = element.parentElement;
    const sibling = element.nextSibling;
    element.remove();
    parent.insertBefore(element, sibling);
  });
  await expectCarouselReady(carousel);
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "first-image",
  );
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "second-image",
  );

  await graphqlMocks.add([
    recipeById(id, images),
    ...detailFragments(id),
    ...detailLazy(id),
  ]);
  const lazyResponses = ["inspirations", "similar"].map((suffix) =>
    page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
    ),
  );
  await page.evaluate(async (recipeId) => {
    await htmx.ajax("GET", `/recipe/${recipeId}`, {
      target: "main",
      select: "main > *",
      swap: "innerHTML",
    });
  }, id);
  carousel = page.locator("recipe-image-carousel");
  await expectCarouselReady(carousel);
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "first-image",
  );
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "second-image",
  );
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  await Promise.all(lazyResponses);

  await graphqlMocks.add([
    {
      operationName: "BrowseSearch",
      variables: { options: { q: "*", page: 1, per_page: 24 } },
      response: {
        data: { ratingsOnline: false, searchRecipes: null },
        errors: [
          {
            message: "Search unavailable",
            path: ["searchRecipes"],
            extensions: {
              code: "service-unavailable",
              status: 503,
              service: "search",
            },
          },
        ],
      },
    },
    {
      operationName: "Overview",
      variables: {},
      response: { data: { recipes: [], ratingsOnline: false } },
    },
    browseIdentity(),
    {
      operationName: "BrowseControls",
      variables: {},
      response: {
        data: {
          maintenance: false,
          myCapabilities: {
            role: "anonymous",
            canManageRecipes: false,
            canManageImages: false,
          },
          recipeEditOnline: false,
        },
      },
    },
  ]);
  const overviewIdentity = page.waitForResponse("**/identity");
  const overviewControls = page.waitForResponse("**/controls");
  await page.getByRole("link", { name: "Zur Startseite" }).click();
  await expect(page).toHaveURL("/");
  expect((await overviewIdentity).status()).toBe(200);
  expect((await overviewControls).status()).toBe(200);
  await expect(page.locator("#browse-controls")).not.toHaveAttribute("hx-get");
  await graphqlMocks.add([
    browseIdentity(),
    recipeById(id, images),
    ...detailFragments(id),
    ...detailLazy(id),
  ]);
  const restoredLazy = ["inspirations", "similar"].map((suffix) =>
    page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
    ),
  );
  await page.goBack();
  await expect(page).toHaveURL(`/recipe/${id}`);
  carousel = page.locator("recipe-image-carousel");
  await expectCarouselReady(carousel);
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "first-image",
  );
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "second-image",
  );
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  await Promise.all(restoredLazy);
});

test("reinserted carousel handles an already-failed image", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const images = [
    { id: "first-image", url: "/images/first.png" },
    { id: "failed-image", url: "/images/second.png" },
  ];
  await setupCarousel(page, graphqlMocks, id, images);
  await page.route("**/missing-reinserted-image*.png", (route) =>
    route.fulfill({ status: 404, contentType: "image/png", body: "" }),
  );

  const carousel = page.locator("recipe-image-carousel");
  await expectCarouselReady(carousel);
  await carousel
    .locator('[data-image-id="failed-image"]')
    .evaluate((image) => image.decode());

  await page.evaluate(async (imageId) => {
    const element = document.querySelector("recipe-image-carousel");
    const parent = element.parentElement;
    const sibling = element.nextSibling;
    const image = element.querySelector(`[data-image-id="${imageId}"]`);
    element.remove();
    await new Promise((resolve, reject) => {
      image.addEventListener("error", resolve, { once: true });
      image.addEventListener(
        "load",
        () => reject(new Error("The failure fixture unexpectedly loaded")),
        { once: true },
      );
      image.src = `/missing-reinserted-image-${Date.now()}.png`;
    });
    parent.insertBefore(element, sibling);
  }, "failed-image");

  await expectCarouselReady(carousel);
  await expect(
    carousel.locator('[data-image-id="failed-image"]'),
  ).toHaveAttribute("src", /image-not-available/);
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "failed-image",
  );
});
