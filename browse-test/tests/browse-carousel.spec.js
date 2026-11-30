import { expect, test } from "./graphql-mocks.js";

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

test("carousel follows collection order and stays local", async ({
  page,
  graphqlMocks,
}) => {
  const id = "carousel-recipe";
  const images = [
    { id: "first-image", url: "/images/first.png" },
    { id: "second-image", url: "/images/second.png" },
  ];
  await graphqlMocks.add([browseIdentity(), recipeById(id, images)]);

  await page.goto(`/recipe/${id}`);
  const carousel = page.locator("recipe-image-carousel");
  await expect(carousel).toHaveAttribute("data-enhanced", "true");
  const region = page.getByRole("region", { name: "Rezeptbilder" });
  await expect(region).toHaveCount(1);
  await expect(carousel.locator(".swiper-slide")).toHaveCount(2);
  await expect(carousel.locator(".swiper-pagination-bullet")).toHaveCount(2);

  const previous = carousel.getByRole("button", { name: "Vorheriges Bild" });
  const next = carousel.getByRole("button", { name: "Nächstes Bild" });
  const active = carousel.locator(".swiper-slide-active img");
  await expect(previous).toBeDisabled();
  await next.click();
  await expect(active).toHaveAttribute("data-image-id", "second-image");
  await expect(previous).toBeEnabled();
  await expect(next).toBeDisabled();
  await carousel.locator(".swiper-pagination-bullet").nth(0).click();
  await expect(active).toHaveAttribute("data-image-id", "first-image");
});

test("failed carousel images keep their position and use the design fallback", async ({
  page,
  graphqlMocks,
}) => {
  const id = "failed-carousel-recipe";
  const images = [
    { id: "failed-image", url: "/missing-carousel-first.png" },
    { id: "available-image", url: "/images/second.png" },
  ];
  await graphqlMocks.add([browseIdentity(), recipeById(id, images)]);
  await page.route("**/missing-carousel-first.png", (route) =>
    route.fulfill({ status: 404, contentType: "image/png", body: "" }),
  );

  await page.goto(`/recipe/${id}`);
  const carousel = page.getByRole("region", { name: "Rezeptbilder" });
  await expect(
    carousel.locator('[data-image-id="failed-image"]'),
  ).toHaveAttribute("src", /image-not-available/);
  await expect(carousel.locator(".swiper-slide")).toHaveCount(2);
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "available-image",
  );
});

test("carousel survives removal and reinsertion", async ({
  page,
  graphqlMocks,
}) => {
  const id = "lifecycle-carousel-recipe";
  const images = [
    { id: "first-image", url: "/images/first.png" },
    { id: "second-image", url: "/images/second.png" },
  ];
  await graphqlMocks.add([browseIdentity(), recipeById(id, images)]);

  await page.goto(`/recipe/${id}`);
  let carousel = page.locator("recipe-image-carousel");
  await expect(carousel).toHaveAttribute("data-enhanced", "true");
  await carousel.getByRole("button", { name: "Nächstes Bild" }).click();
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
});

test("reinserted carousel handles an already-failed image", async ({
  page,
  graphqlMocks,
}) => {
  const id = "reinserted-carousel-recipe";
  const images = [
    { id: "first-image", url: "/images/first.png" },
    { id: "failed-image", url: "/missing-reinserted-image.png" },
  ];
  await graphqlMocks.add([browseIdentity(), recipeById(id, images)]);
  await page.route("**/missing-reinserted-image*.png", (route) =>
    route.fulfill({ status: 404, contentType: "image/png", body: "" }),
  );

  await page.goto(`/recipe/${id}`);
  const carousel = page.locator("recipe-image-carousel");
  await expect(carousel).toHaveAttribute("data-enhanced", "true");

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
