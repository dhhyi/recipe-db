import { expect } from "./graphql-mocks.js";

export const recipes = Array.from({ length: 12 }, (_, index) => ({
  id: `degraded-${index + 1}`,
  name:
    index === 0
      ? "E2E Milchreis"
      : `E2E Milchreis ${String(index + 1).padStart(2, "0")}`,
}));

const error = (service, path) => ({
  message: `${service} service is unavailable`,
  path,
  extensions: { code: "service-unavailable", status: 503, service },
});

export function identity(role) {
  return {
    operationName: "BrowseIdentity",
    variables: {},
    response: {
      data: { maintenance: false, myCapabilities: { role }, myEmail: null },
    },
  };
}

export function controls(role, detail = false) {
  return {
    operationName: detail ? "RecipeControls" : "BrowseControls",
    variables: {},
    response: {
      data: {
        maintenance: false,
        myCapabilities: {
          role,
          canManageRecipes: role === "owner",
          canManageImages: role === "owner",
        },
        recipeEditOnline: true,
        ...(detail ? { imagesOnline: false, imageEditOnline: true } : {}),
      },
    },
  };
}

export function overview() {
  return [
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
      response: {
        data: {
          recipes: recipes.map((recipe) => ({
            ...recipe,
            tags: null,
            image: null,
            rating: null,
          })),
          ratingsOnline: false,
        },
        errors: recipes.flatMap((_, index) =>
          [
            ["tags", "tags"],
            ["images", "image"],
            ["ratings", "rating"],
          ].map(([service, field]) =>
            error(service, ["recipes", index, field]),
          ),
        ),
      },
    },
  ];
}

export function detail(id, role) {
  return [
    {
      operationName: "RecipeById",
      variables: { id },
      response: {
        data: {
          tagCategories: null,
          recipe: {
            id,
            name: recipes[0].name,
            updatedAt: "2026-01-01T00:00:00Z",
            method:
              "Milchreis und Milch langsam aufkochen.\n\nUnter Rühren garen und mit Salz abschmecken.",
            tags: null,
            image: null,
            images: null,
            ingredients: [
              { amount: "200", unit: "g", name: "Milchreis", optional: null },
              { amount: "500", unit: "ml", name: "Milch", optional: null },
              { amount: null, unit: null, name: "Salz", optional: null },
              { amount: null, unit: null, name: "Zimt", optional: true },
            ],
            rating: null,
          },
        },
        errors: [
          error("tags", ["tagCategories"]),
          error("tags", ["recipe", "tags"]),
          error("images", ["recipe", "image"]),
          error("images", ["recipe", "images"]),
          error("ratings", ["recipe", "rating"]),
        ],
      },
    },
    {
      operationName: "RecipeTags",
      variables: { id },
      response: {
        data: {
          maintenance: false,
          tagCategories: null,
          myCapabilities: { role, canManageRecipes: role === "owner" },
          recipe: { id, tags: null },
        },
        errors: [
          error("tags", ["tagCategories"]),
          error("tags", ["recipe", "tags"]),
        ],
      },
    },
    {
      operationName: "RecipeInspirations",
      variables: { id },
      response: {
        data: { recipe: { id, inspirations: null }, inspirationsOnline: false },
        errors: [error("inspirations", ["recipe", "inspirations"])],
      },
    },
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: id },
      response: {
        data: { similarRecipeIds: null },
        errors: [error("tags", ["similarRecipeIds"])],
      },
    },
  ];
}

export async function screenshot(page, role, name) {
  await page.mouse.move(0, 0);
  await page.evaluate(async () => {
    window.scrollTo(0, 0);
    await document.fonts.ready;
  });
  return role === "owner" ? name : `${role}-${name}`;
}

export async function expectHeader(page, role) {
  const header = page.locator("header-component");
  await expect(header).toHaveAttribute("auth-role", role);
  if ((await header.getAttribute("auth-enabled")) === null) {
    await expect(header.locator("a[href^='/oauth2/']")).toHaveCount(0);
    await expect(header.locator("details.dropdown")).toHaveCount(0);
  } else if (role === "anonymous") {
    const login = header.getByRole("link", { name: "Anmelden", exact: true });
    await expect(login).toBeVisible();
    await expect(login).toHaveAttribute("data-screenshot-hide", "");
  } else {
    const profile = header.locator("details.dropdown");
    await expect(profile).toBeVisible();
    await expect(profile).toHaveAttribute("data-screenshot-hide", "");
    await expect(profile.locator(".profile-menu")).toHaveAttribute(
      "data-screenshot-hide",
      "",
    );
  }
}
