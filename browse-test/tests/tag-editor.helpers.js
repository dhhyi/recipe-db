import { expect } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import { tagCategories } from "./tag-category-mocks.js";

export function assignments(id, tags = []) {
  return {
    operationName: "RecipeTags",
    variables: { id },
    response: {
      data: {
        maintenance: false,
        tagCategories,
        myCapabilities: { role: "owner", canManageRecipes: true },
        recipe: { id, tags },
      },
    },
  };
}

export function inventory(tags) {
  return {
    operationName: "TagInventory",
    variables: {},
    response: { data: { tags } },
  };
}

export function searchTags(query, tags, assigned = []) {
  return {
    operationName: "SearchTags",
    variables: { query, excludedTagIds: assigned.map((tag) => tag.id) },
    response: { data: { searchTags: tags } },
  };
}

export function emptyTagSearch(tags, assigned = []) {
  const excluded = new Set(assigned.map((tag) => tag.id));
  return searchTags(
    "",
    tags.filter((tag) => !excluded.has(tag.id)),
    assigned,
  );
}

export function addTag(recipeId, tagId) {
  return {
    operationName: "AddRecipeTag",
    variables: { recipeId, tagId },
    response: { data: { addRecipeTag: true } },
  };
}

export function removeTag(recipeId, tagId) {
  return {
    operationName: "RemoveRecipeTag",
    variables: { recipeId, tagId },
    response: { data: { removeRecipeTag: true } },
  };
}

export async function setupTagRecipe(page, graphqlMocks, id, tags = []) {
  const recipe = recipeById(id, []);
  recipe.response.data.recipe.tags = tags;
  const fragments = detailFragments(id);
  fragments[0] = assignments(id, tags);
  fragments[1] = controls("owner", true);
  await graphqlMocks.add([
    identity("owner"),
    recipe,
    ...fragments,
    ...detailLazy(id),
  ]);
  const responses = Promise.all(
    ["inspirations", "similar"].map((suffix) =>
      page.waitForResponse(
        (response) =>
          new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
      ),
    ),
  );
  await page.goto(`/recipe/${id}`);
  await expect(
    page.getByRole("button", { name: "Tags bearbeiten" }),
  ).toBeVisible();
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  for (const response of await responses) expect(response.ok()).toBeTruthy();
}

export async function openTagDialog(page) {
  await page.getByRole("button", { name: "Tags bearbeiten" }).click();
  const dialog = page.locator("#recipe-tags-dialog");
  await expect(dialog).toBeVisible();
  await expect(dialog).toHaveAttribute("closedby", "any");
  return dialog;
}

export function tagOptions(dialog) {
  return dialog.locator("#recipe-tag-options button[type='submit']");
}

export async function expectTagQuery(dialog, query) {
  await expect(dialog.locator("#recipe-tag-options > ul")).toHaveAttribute(
    "data-query",
    query,
  );
}

export async function closeTagDialog(page, dialog, id) {
  const refreshed = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === `/recipe/${id}/tags` &&
      !new URL(response.url()).searchParams.has("edit") &&
      response.request().method() === "GET",
  );
  await dialog.getByRole("button", { name: "Schließen" }).click();
  await expect(dialog).toBeHidden();
  expect((await refreshed).status()).toBe(200);
  await expect(
    page.getByRole("button", { name: "Tags bearbeiten" }),
  ).toBeEnabled();
}
