import { expect, test } from "./graphql-mocks.js";

const emptyVariables = {};
const browseOptions = { options: { q: "*", page: 1, per_page: 24 } };

function browseServices() {
  return {
    operationName: "BrowseServices",
    variables: emptyVariables,
    response: { data: { searchOnline: true, ratingsOnline: false } },
  };
}

function browseSearchError() {
  return {
    operationName: "BrowseSearch",
    variables: browseOptions,
    response: {
      data: null,
      errors: [{ message: "search unavailable" }],
    },
  };
}

function browseSearchSuccess(recipes = []) {
  return {
    operationName: "BrowseSearch",
    variables: browseOptions,
    response: {
      data: {
        searchRecipes: {
          recipes,
          found: recipes.length,
          page: 1,
          perPage: 24,
        },
      },
    },
  };
}

function browseControls() {
  return {
    operationName: "BrowseControls",
    variables: emptyVariables,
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
  };
}

function browseIdentity() {
  return {
    operationName: "BrowseIdentity",
    variables: emptyVariables,
    response: {
      data: {
        maintenance: false,
        myCapabilities: { role: "anonymous" },
        myEmail: null,
      },
    },
  };
}

function expectBrowsePage(recipes = []) {
  return [
    browseServices(),
    browseSearchSuccess(recipes),
    browseControls(),
    browseIdentity(),
  ];
}

async function expectErrorPage(page, status) {
  const response = await page.goto("http://browse:3000/");
  expect(response).not.toBeNull();
  expect(response.status()).toBe(status);
  await expect(page).toHaveTitle(
    "Rezepte konnten nicht geladen werden | RezeptDB",
  );
  await expect(page.locator("main > p.feedback.error")).toHaveText(
    "Rezepte konnten nicht geladen werden.",
  );
}

test("category pills use service colors with readable explicit and automatic themes", async ({
  page,
  graphqlMocks,
}) => {
  const colors = [
    "#93c5fd",
    "#86efac",
    "#d8b4fe",
    "#9ca3af",
    "#000000",
    "#ffffff",
  ];
  const recipes = colors.map((color, index) => ({
    id: `recipe-${index}`,
    name: `Recipe ${index}`,
    tags: [
      {
        id: `tag-${index}`,
        name: `Tag ${index}`,
        category: { id: `category-${index}`, name: `Category ${index}`, color },
      },
    ],
    image: null,
    rating: null,
  }));
  await graphqlMocks.add(expectBrowsePage(recipes));
  await page.goto("/");
  const pills = page.locator("[data-recipe-tag]");
  await expect(pills).toHaveCount(colors.length);
  for (const [index, color] of colors.entries()) {
    await expect(pills.nth(index)).toHaveAttribute(
      "aria-label",
      `Category ${index}: Tag ${index}`,
    );
    await expect(pills.nth(index)).toHaveAttribute("style", new RegExp(color));
  }

  for (const [preference, explicit, dark] of [
    ["light", null, false],
    ["dark", null, true],
    ["dark", "light", false],
    ["light", "dark", true],
  ]) {
    await page.emulateMedia({ colorScheme: preference });
    await page.evaluate((theme) => {
      if (theme) document.documentElement.dataset.theme = theme;
      else delete document.documentElement.dataset.theme;
    }, explicit);
    await pills.evaluateAll(async (elements) => {
      await Promise.all(
        elements.flatMap((element) =>
          element.getAnimations().map((animation) => animation.finished),
        ),
      );
    });
    const backgrounds = new Set();
    const foregrounds = new Set();
    for (let index = 0; index < colors.length; index++) {
      const { contrast, backgroundLuminance, backgroundColor, textColor } =
        await pills.nth(index).evaluate((element) => {
          function channels(value) {
            const canvas = document.createElement("canvas");
            canvas.width = canvas.height = 1;
            const context = canvas.getContext("2d");
            context.fillStyle = value;
            context.fillRect(0, 0, 1, 1);
            return [...context.getImageData(0, 0, 1, 1).data].slice(0, 3);
          }
          function luminance(value) {
            const [r, g, b] = channels(value).map((part) => {
              const n = part / 255;
              return n <= 0.04045 ? n / 12.92 : ((n + 0.055) / 1.055) ** 2.4;
            });
            return 0.2126 * r + 0.7152 * g + 0.0722 * b;
          }
          const style = getComputedStyle(element);
          const foreground = luminance(style.color);
          const background = luminance(style.backgroundColor);
          return {
            contrast:
              (Math.max(foreground, background) + 0.05) /
              (Math.min(foreground, background) + 0.05),
            backgroundLuminance: background,
            backgroundColor: style.backgroundColor,
            textColor: style.color,
          };
        });
      backgrounds.add(backgroundColor);
      foregrounds.add(textColor);
      expect(
        contrast,
        `${preference}/${explicit} ${colors[index]}`,
      ).toBeGreaterThanOrEqual(4.5);
      if (dark) expect(backgroundLuminance).toBeLessThan(0.1);
      else expect(backgroundLuminance).toBeGreaterThan(0.5);
    }
    expect(backgrounds.size, `${preference}/${explicit} backgrounds`).toBe(
      colors.length,
    );
    expect(foregrounds.size, `${preference}/${explicit} text colors`).toBe(
      colors.length,
    );
  }
});

test("Browse renders a mocked GraphQL search error", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add([browseServices(), browseSearchError()]);

  await expectErrorPage(page, 502);
});
test("the shared header can recover Browse after a GraphQL search failure", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add(expectBrowsePage());
  await page.goto("/");

  const banner = page.locator("header-component a[href='/']");
  await expect(banner).toBeVisible();
  await expect(banner).toHaveAttribute("href", "/");
  await expect(page.locator("header-component")).toHaveAttribute(
    "auth-role",
    "anonymous",
  );
  await expect(page.locator("#browse-controls")).not.toHaveAttribute("hx-get");

  await graphqlMocks.add([
    browseServices(),
    browseSearchError(),
    browseIdentity(),
  ]);
  let responsePromise = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === "/" &&
      response.request().headers()["hx-boosted"] === "true",
  );
  await banner.focus();
  await page.keyboard.press("Enter");
  expect((await responsePromise).status()).toBe(503);
  await expect(banner).toBeVisible();
  await expect(
    page.getByRole("heading", { name: "Alle Rezepte", exact: true }),
  ).toBeVisible();

  await graphqlMocks.add([
    browseServices(),
    browseSearchSuccess(),
    browseControls(),
  ]);
  responsePromise = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === "/" &&
      response.request().headers()["hx-boosted"] === "true",
  );
  const identityResponse = page.waitForResponse("**/identity");
  const controlsResponse = page.waitForResponse("**/controls");
  await banner.click();
  expect((await responsePromise).status()).toBe(200);
  expect((await identityResponse).status()).toBe(200);
  expect((await controlsResponse).status()).toBe(200);
  await expect(
    page.getByRole("heading", { name: "Alle Rezepte", exact: true }),
  ).toBeVisible();
  await expect(page.locator("header-component")).toHaveCount(1);
  await expect(page.locator("main")).toHaveCount(1);
});

test("boosted recipe errors replace previous Browse pages", async ({
  page,
  graphqlMocks,
}) => {
  const recipe = {
    id: "mock-recipe",
    name: "Mock soup",
    tags: [],
    image: null,
    rating: null,
  };
  await graphqlMocks.add(expectBrowsePage([recipe]));
  await page.goto("/");
  const link = page.locator('a[href="/recipe/mock-recipe"]').first();
  await expect(link).toBeVisible();
  await expect(page.locator("header-component")).toHaveAttribute(
    "auth-role",
    "anonymous",
  );

  await graphqlMocks.add([
    {
      operationName: "RecipeById",
      variables: { id: recipe.id },
      response: {
        data: null,
        errors: [{ message: "recipe service unavailable" }],
      },
    },
    browseIdentity(),
  ]);
  let responsePromise = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === `/recipe/${recipe.id}` &&
      response.request().headers()["hx-boosted"] === "true",
  );
  await link.click();
  let response = await responsePromise;
  expect(response.status()).toBe(500);
  await expect(page).toHaveURL(`/recipe/${recipe.id}`);
  await expect(page).toHaveTitle(
    "Rezept konnte nicht geladen werden | RezeptDB",
  );
  await expect(page.locator("main > p.feedback.error")).toHaveText(
    "Rezept konnte nicht geladen werden.",
  );

  await graphqlMocks.add([
    browseServices(),
    browseSearchSuccess([recipe]),
    browseControls(),
  ]);
  responsePromise = page.waitForResponse(
    (result) =>
      new URL(result.url()).pathname === "/" &&
      result.request().headers()["hx-boosted"] === "true",
  );
  await page.locator("header-component a[href='/']").click();
  response = await responsePromise;
  expect(response.status()).toBe(200);
  await expect(link).toBeVisible();

  await graphqlMocks.add([
    {
      operationName: "RecipeById",
      variables: { id: recipe.id },
      response: { data: { tagCategories: [], recipe: null } },
    },
  ]);
  responsePromise = page.waitForResponse(
    (result) =>
      new URL(result.url()).pathname === `/recipe/${recipe.id}` &&
      result.request().headers()["hx-boosted"] === "true",
  );
  await link.click();
  response = await responsePromise;
  expect(response.status()).toBe(404);
  await expect(page).toHaveURL(`/recipe/${recipe.id}`);
  await expect(page).toHaveTitle("Rezept nicht gefunden | RezeptDB");
  await expect(page.locator("main > p.feedback.error")).toHaveText(
    "Rezept nicht gefunden.",
  );
});
