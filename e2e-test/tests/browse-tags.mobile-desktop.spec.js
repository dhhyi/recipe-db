import { test as base, expect, graphql } from "./fixtures.js";

function tagFilter(id) {
  const literal = id.replaceAll("\\", "\\\\").replaceAll('"', '\\"');
  return `tag_ids:="${literal}"`;
}

async function findOrCreateTag(request, category, name) {
  const { tags } = await graphql(
    request,
    "query { tags { id category { id } name } }",
  );
  let tag = tags.find(
    (candidate) =>
      candidate.category.id === category && candidate.name === name,
  );
  if (!tag) {
    const { createTag } = await graphql(
      request,
      "mutation($category: ID!, $name: String!) { createTag(category: $category, name: $name) { id category { id } name } }",
      { category, name },
    );
    tag = createTag;
  }
  return tag;
}

async function createRecipe(request, name) {
  const { createRecipe } = await graphql(
    request,
    "mutation($value: RecipeInput!) { createRecipe(value: $value) { id name } }",
    {
      value: {
        name,
        ingredients: [{ name: "Milchreis" }],
        method: "Langsam garen und regelmäßig umrühren.",
      },
    },
  );
  return createRecipe;
}

async function assignTag(request, recipe, tag) {
  await graphql(
    request,
    "mutation($recipeId: ID!, $add: [ID!]!, $remove: [ID!]!) { changeRecipeTags(recipeId: $recipeId, addTagIds: $add, removeTagIds: $remove) { id } }",
    { recipeId: recipe.id, add: [tag.id], remove: [] },
  );
}

async function filteredRecipeIds(request, filterBy, query = "*") {
  const { searchRecipes } = await graphql(
    request,
    "query($options: JSON!) { searchRecipes(options: $options) { recipes { id } } }",
    { options: { q: query, filter_by: filterBy, per_page: 100 } },
  );
  return searchRecipes.recipes.map((recipe) => recipe.id).sort();
}

async function waitForFilteredRecipes(request, filterBy, expectedIDs) {
  await expect
    .poll(() => filteredRecipeIds(request, filterBy), {
      message: `Recipes converge for filter ${filterBy}`,
      timeout: 60_000,
    })
    .toEqual([...expectedIDs].sort());
}

const test = base.extend({
  context: async ({ ownerIdentity }, use) => {
    await use(ownerIdentity.browserContext);
  },
  page: async ({ context }, use) => {
    const page = await context.newPage();
    await use(page);
    await page.close();
  },
});

test.describe.configure({ timeout: 120_000 });

test("clicking an exact tag finds indexed recipes without same-name category leakage", async ({
  page,
  request,
  basicRecipe: recipe,
}) => {
  const name = "E2E Filter Identität";
  const tag = await findOrCreateTag(request, "course", name);
  const otherTag = await findOrCreateTag(request, "cuisine", name);
  const unrelated = await createRecipe(
    request,
    "E2E Milchreis andere Kategorie",
  );
  await assignTag(request, recipe, tag);
  await assignTag(request, unrelated, otherTag);
  await waitForFilteredRecipes(request, tagFilter(tag.id), [recipe.id]);
  await waitForFilteredRecipes(request, tagFilter(otherTag.id), [unrelated.id]);
  await page.goto("/");
  await page
    .locator(`[data-recipe-id="${recipe.id}"] [data-recipe-tag]`)
    .click();

  expect(new URL(page.url()).searchParams.get("filter_by")).toBe(
    tagFilter(tag.id),
  );
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Suchergebnisse für Tag „E2E Filter Identität“",
  );
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-found",
    "1",
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(1);
  await expect(page.locator(`[data-recipe-id="${recipe.id}"]`)).toBeVisible();
  await expect(page.locator(`[data-recipe-id="${unrelated.id}"]`)).toHaveCount(
    0,
  );
});

async function openTagDialog(page) {
  await page.getByRole("button", { name: "Tags bearbeiten" }).click();
  const dialog = page.locator("#recipe-tags-dialog");
  await expect(dialog).toBeVisible();
  await expect(dialog).toHaveAttribute("closedby", "any");
  return dialog;
}

function tagOptions(dialog) {
  return dialog.locator("#recipe-tag-options button[type='submit']");
}

async function expectTagQuery(dialog, query) {
  await expect(dialog.locator("#recipe-tag-options > ul")).toHaveAttribute(
    "data-query",
    query,
  );
}

test("tag assignments made while the dialog is open are fresh after close and reopen", async ({
  page,
  request,
  basicRecipe: recipe,
}) => {
  const tag = await findOrCreateTag(request, "course", "E2E Frisch");
  await page.goto(`/recipe/${recipe.id}`);
  const dialog = await openTagDialog(page);
  await assignTag(request, recipe, tag);

  const detailReload = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === `/recipe/${recipe.id}/tags` &&
      response.request().method() === "GET" &&
      !new URL(response.url()).searchParams.has("edit"),
  );
  await dialog.getByRole("button", { name: "Schließen" }).press("Escape");
  await expect(dialog).toBeHidden();
  expect((await detailReload).status()).toBe(200);
  await expect(page.locator("#recipe-tags [data-recipe-tag]")).toHaveText(
    tag.name,
  );

  await openTagDialog(page);
  await expect(
    dialog.getByRole("button", { name: `${tag.name} entfernen` }),
  ).toBeVisible();
});

test("owner tag assignments and removals persist across a page reload", async ({
  page,
  request,
  basicRecipe: recipe,
}) => {
  const tag = await findOrCreateTag(request, "course", "E2E Gespeichert");
  const savedTagIDs = async () => {
    const data = await graphql(
      request,
      "query($id: ID!) { recipe(id: $id) { tags { id } } }",
      { id: recipe.id },
    );
    return data.recipe.tags.map((saved) => saved.id);
  };
  await page.goto(`/recipe/${recipe.id}`);
  const dialog = await openTagDialog(page);
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  await search.fill(tag.name);
  await expectTagQuery(dialog, tag.name);
  await expect(tagOptions(dialog)).toHaveCount(1);
  const assigned = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === `/recipe/${recipe.id}/tags` &&
      response.request().method() === "POST",
  );
  await search.press("Enter");
  const response = await assigned;
  expect(response.status()).toBe(200);
  expect(response.request().headers()["hx-request"]).toBe("true");
  await expect(
    dialog.getByRole("button", { name: `${tag.name} entfernen` }),
  ).toBeVisible();
  await expect.poll(savedTagIDs).toContain(tag.id);
  await dialog.getByRole("button", { name: "Schließen" }).click();
  await expect(dialog).toBeHidden();
  await page.reload();
  await expect(page.locator("#recipe-tags a[data-recipe-tag]")).toHaveText(
    tag.name,
  );

  await openTagDialog(page);
  await dialog.getByRole("button", { name: `${tag.name} entfernen` }).click();
  await expect(
    dialog.getByRole("button", { name: `${tag.name} entfernen` }),
  ).toHaveCount(0);
  await expect.poll(savedTagIDs).not.toContain(tag.id);
  await dialog.getByRole("button", { name: "Schließen" }).click();
  await expect(dialog).toBeHidden();
  await page.reload();
  await expect(
    page.getByRole("button", { name: "Tags bearbeiten", exact: true }),
  ).toBeVisible();
  await expect(page.locator("#recipe-tags a[data-recipe-tag]")).toHaveCount(0);
});
