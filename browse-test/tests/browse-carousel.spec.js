import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { detailFragments, detailLazy, recipeControls } from "./detail-mocks.js";

function browseIdentity() {
  return {
    operationName: "BrowseIdentity",
    variables: {},
    response: {
      data: {
        maintenance: false,
        myCapabilities: { role: "anonymous" },
        myEmail: null,
      },
    },
  };
}

function recipeById(id, images) {
  return {
    operationName: "RecipeById",
    variables: { id },
    response: {
      data: {
        recipe: {
          id,
          name: "Mock carousel recipe",
          updatedAt: "2026-01-01T00:00:00Z",
          method: "Mock recipe",
          tags: [],
          image: images[0]
            ? { url: images[0].url, thumbUrl: images[0].url }
            : null,
          images,
          ingredients: [],
          rating: { recipeId: id, average: 0, count: 0 },
        },
      },
    },
  };
}

async function setupCarousel(page, graphqlMocks, id, images) {
  await page.route("**/images/*.png", (route) =>
    route.fulfill({
      contentType: "image/svg+xml",
      body: '<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>',
    }),
  );
  await graphqlMocks.add([
    browseIdentity(),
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
  await page.goto(`/recipe/${id}`);
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  await Promise.all(lazyResponses);
  await page.evaluate(() => window.scrollTo(0, 0));
}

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
  await expect(carousel).toHaveAttribute("data-enhanced", "true");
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

test.describe("touch navigation", () => {
  test.use({
    hasTouch: true,
    isMobile: true,
    viewport: { width: 390, height: 844 },
  });

  test("swiping advances the carousel", async ({ page, graphqlMocks }) => {
    const id = randomUUID();
    const images = [
      { id: "first-image", url: "/images/first.png" },
      { id: "second-image", url: "/images/second.png" },
    ];
    await setupCarousel(page, graphqlMocks, id, images);
    const carousel = page.locator("recipe-image-carousel");
    await expect(carousel).toHaveAttribute("data-enhanced", "true");
    const box = await carousel.locator(".swiper").boundingBox();
    const session = await page.context().newCDPSession(page);
    try {
      await session.send("Input.dispatchTouchEvent", {
        type: "touchStart",
        touchPoints: [
          { x: box.x + box.width * 0.75, y: box.y + box.height / 2, id: 1 },
        ],
      });
      for (let step = 1; step <= 8; step += 1) {
        await session.send("Input.dispatchTouchEvent", {
          type: "touchMove",
          touchPoints: [
            {
              x: box.x + box.width * (0.75 - (0.65 * step) / 8),
              y: box.y + box.height / 2,
              id: 1,
            },
          ],
        });
        await page.waitForTimeout(20);
      }
      await session.send("Input.dispatchTouchEvent", {
        type: "touchEnd",
        touchPoints: [],
      });
    } finally {
      await session.detach();
    }
    await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
      "data-image-id",
      "second-image",
    );
  });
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
  await expect(carousel).toHaveAttribute("data-enhanced", "true");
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
  await expect(carousel).toHaveAttribute("data-enhanced", "true");
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "first-image",
  );
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "second-image",
  );

  await graphqlMocks.add([...detailFragments(id), ...detailLazy(id)]);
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
  await expect(carousel).toHaveAttribute("data-enhanced", "true");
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
      operationName: "BrowseServices",
      variables: {},
      response: { data: { searchOnline: false, ratingsOnline: false } },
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
  await page.getByRole("link", { name: "Zur Startseite" }).click();
  await expect(page).toHaveURL("/");
  await graphqlMocks.add([
    browseIdentity(),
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
  await expect(carousel).toHaveAttribute("data-enhanced", "true");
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
  await expect(carousel).toHaveAttribute("data-enhanced", "true");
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

  await expect(carousel).toHaveAttribute("data-enhanced", "true");
  await expect(
    carousel.locator('[data-image-id="failed-image"]'),
  ).toHaveAttribute("src", /image-not-available/);
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "failed-image",
  );
});
