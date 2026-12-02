import { expect } from "./graphql-mocks.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import { tagCategories } from "./tag-category-mocks.js";

export function browseIdentity() {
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

export function recipeById(id, images) {
  return {
    operationName: "RecipeById",
    variables: { id },
    response: {
      data: {
        tagCategories,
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

export async function expectCarouselReady(carousel) {
  await expect(
    carousel.getByRole("button", { name: "Nächstes Bild" }),
  ).toBeVisible();
}

export async function setupCarousel(page, graphqlMocks, id, images) {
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
