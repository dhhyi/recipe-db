import { expect, test } from "./graphql-mocks.js";
import { tagCategories } from "./tag-category-mocks.js";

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

async function expectErrorPage(page, { status, title, message }) {
  await expect(page).toHaveTitle(title);
  await expect(page.locator("header-component")).toHaveCount(1);
  await expect(page.locator("main")).toHaveCount(1);
  await expect(page.locator("main > p")).toHaveText(message);
  await expect(page.locator("main").locator("form, h1, a, button")).toHaveCount(
    0,
  );
  await expect(page.locator('link[href="/design/styles.css"]')).toHaveCount(1);
  expect(status).toBeGreaterThanOrEqual(400);
}

test("unknown routes keep their status, shared layout, and message", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add([browseIdentity()]);
  const testCase = {
    status: 404,
    title: "Seite nicht gefunden | RezeptDB",
    message: "Seite nicht gefunden.",
  };
  const response = await page.goto("/does-not-exist");
  expect(response.status()).toBe(testCase.status);
  await expect(page.locator("header-component")).toHaveAttribute(
    "auth-role",
    "anonymous",
  );
  await expectErrorPage(page, testCase);
});

test("invalid page parameters keep their status and message", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add([browseIdentity()]);
  const testCase = {
    status: 400,
    title: "Ungültige Suchparameter | RezeptDB",
    message: "Ungültige Suchparameter.",
  };
  const response = await page.goto("/?page=invalid");
  expect(response.status()).toBe(testCase.status);
  await expect(page.locator("header-component")).toHaveAttribute(
    "auth-role",
    "anonymous",
  );
  await expectErrorPage(page, testCase);
});

test("invalid sort parameters keep their status and message", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add([
    {
      operationName: "BrowseServices",
      variables: {},
      response: { data: { searchOnline: true, ratingsOnline: false } },
    },
    {
      operationName: "BrowseSearch",
      variables: {
        options: {
          q: "*",
          sort_by: "unknown_sort_field:desc",
          page: 1,
          per_page: 24,
        },
      },
      response: {
        errors: [
          {
            message: "invalid Typesense sort",
            extensions: { code: "invalid-search-options", status: 400 },
          },
        ],
      },
    },
    browseIdentity(),
  ]);
  const testCase = {
    status: 400,
    title: "Sortierung konnte nicht angewendet werden | RezeptDB",
    message: "Sortierung konnte nicht angewendet werden.",
  };
  const response = await page.goto("/?sort_by=unknown_sort_field%3Adesc");
  expect(response.status()).toBe(testCase.status);
  await expect(page.locator("header-component")).toHaveAttribute(
    "auth-role",
    "anonymous",
  );
  await expectErrorPage(page, testCase);
});

test("a missing recipe keeps its status, shared layout, and message", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add([
    {
      operationName: "RecipeById",
      variables: { id: "missing-recipe" },
      response: { data: { tagCategories, recipe: null } },
    },
    browseIdentity(),
  ]);

  const testCase = {
    status: 404,
    title: "Rezept nicht gefunden | RezeptDB",
    message: "Rezept nicht gefunden.",
  };
  const response = await page.goto("/recipe/missing-recipe");
  expect(response.status()).toBe(testCase.status);
  await expect(page.locator("header-component")).toHaveAttribute(
    "auth-role",
    "anonymous",
  );
  await expectErrorPage(page, testCase);
});
