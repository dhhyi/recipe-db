import { expect } from "@playwright/test";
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

export function recipeById(id, ingredients) {
  return {
    operationName: "RecipeById",
    variables: { id },
    response: {
      data: {
        tagCategories,
        recipe: {
          id,
          name: `Mock ${id}`,
          updatedAt: "2026-01-01T00:00:00Z",
          method: "Mock method",
          tags: [],
          image: null,
          images: [],
          ingredients: ingredients.map((name) => ({
            name,
            amount: "4",
            unit: "",
            optional: false,
          })),
          rating: { recipeId: id, average: 0, count: 0 },
        },
      },
    },
  };
}

export async function expectBringDestination(page, recipeId) {
  const action = page.getByRole("link", {
    name: "Auf die Einkaufsliste",
    exact: true,
  });
  await expect(action).toBeVisible();
  await action.focus();
  await expect(action).toBeFocused();
  const link = new URL(await action.getAttribute("href"));
  expect(link.origin + link.pathname).toBe(
    "https://api.getbring.com/rest/bringrecipes/deeplink",
  );
  expect(new URL(link.searchParams.get("url")).pathname).toBe(
    `/recipe/${recipeId}`,
  );
  expect(link.searchParams.get("baseQuantity")).toBe("4");
  expect(
    await action.evaluate((element) =>
      Math.abs(
        element.getBoundingClientRect().right -
          element.closest("table").getBoundingClientRect().right,
      ),
    ),
  ).toBeLessThan(1);
}
