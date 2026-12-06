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
          hits: recipes.map(({ image, ...recipe }) => ({
            ...recipe,
            thumbnailUrl: image?.thumbUrl ?? null,
          })),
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
