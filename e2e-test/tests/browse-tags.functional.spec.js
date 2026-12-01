import {
  test as base,
  expect,
  graphql,
  uploadImage,
  waitForImageDecoded,
} from "./fixtures.js";

function tagFilter(id) {
  const literal = id.replaceAll("\\", "\\\\").replaceAll('"', '\\"');
  return `tag_ids:="${literal}"`;
}

async function findOrCreateTag(request, category, name) {
  const { tags } = await graphql(
    request,
    "query { tags { id category name } }",
  );
  let tag = tags.find(
    (candidate) => candidate.category === category && candidate.name === name,
  );
  if (!tag) {
    const { createTag } = await graphql(
      request,
      "mutation($category: TagCategory!, $name: String!) { createTag(category: $category, name: $name) { id category name } }",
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
  tagSearchRecipes: async ({ request, basicRecipe }, use) => {
    await uploadImage(request, basicRecipe, "milchreis.png");
    await graphql(
      request,
      "mutation($id: ID!, $rating: Int!) { rate(id: $id, rating: $rating) { average count } }",
      { id: basicRecipe.id, rating: 5 },
    );
    const name = "E2E Filter Identität";
    const tag = await findOrCreateTag(request, "COURSE", name);
    const sameNameOtherCategory = await findOrCreateTag(
      request,
      "CUISINE",
      name,
    );
    const matches = [basicRecipe];
    await assignTag(request, basicRecipe, tag);
    for (let index = 1; index < 25; index += 1) {
      const recipe = await createRecipe(
        request,
        `E2E Milchreis ${String(index).padStart(2, "0")}`,
      );
      await assignTag(request, recipe, tag);
      matches.push(recipe);
    }
    await assignTag(request, matches[0], sameNameOtherCategory);
    const unrelated = await createRecipe(request, "E2E Milchreis ähnlich");
    await assignTag(request, unrelated, sameNameOtherCategory);
    await waitForFilteredRecipes(
      request,
      tagFilter(tag.id),
      matches.map((recipe) => recipe.id),
    );
    await waitForFilteredRecipes(request, tagFilter(sameNameOtherCategory.id), [
      matches[0].id,
      unrelated.id,
    ]);
    await use({ tag, sameNameOtherCategory, matches, unrelated });
  },
});

test.describe.configure({ timeout: 120_000 });

test("clicking an exact tag finds indexed recipes without same-name category leakage", async ({
  page,
  request,
  basicRecipe: recipe,
}) => {
  const name = "E2E Filter Identität";
  const tag = await findOrCreateTag(request, "COURSE", name);
  const otherTag = await findOrCreateTag(request, "CUISINE", name);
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

test("recipe card title, image, and rating still navigate to detail", async ({
  page,
  tagSearchRecipes: { matches },
}) => {
  const recipe = matches[0];
  for (const slot of ["title", "image", "rating"]) {
    await page.goto(`/?q=${encodeURIComponent(recipe.name)}`);
    const link = page.locator(
      `[data-recipe-id="${recipe.id}"] a[slot="${slot}"]`,
    );
    await expect(link).toBeVisible();
    if (slot === "image") {
      await waitForImageDecoded(link.locator("img"));
    }
    if (slot !== "image") {
      await link.hover();
      await expect(link).toHaveCSS("text-decoration-line", "none");
      await link.focus();
      await expect(link).toHaveCSS("text-decoration-line", "none");
    }
    const tagLink = page
      .locator(`[data-recipe-id="${recipe.id}"] a[data-recipe-tag]`)
      .first();
    await tagLink.hover();
    await expect(tagLink).toHaveCSS("text-decoration-line", "underline");
    await tagLink.focus();
    await expect(tagLink).toHaveCSS("text-decoration-line", "underline");
    await link.click();
    await expect(page).toHaveURL(new RegExp(`/recipe/${recipe.id}$`));
  }
});

test("detail view tags link to filtered search while edit mode remains non-navigating", async ({
  page,
  tagSearchRecipes: { tag, matches },
}) => {
  const recipe = matches[0];
  await page.goto(`/recipe/${recipe.id}`);
  const tagLink = page.locator("#recipe-tags a[data-recipe-tag]");
  await expect(tagLink).toHaveCount(2);
  await page.getByRole("link", { name: `Gang: ${tag.name}` }).click();
  expect(new URL(page.url()).searchParams.get("filter_by")).toBe(
    tagFilter(tag.id),
  );
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Suchergebnisse für Tag „E2E Filter Identität“",
  );

  await page.goto(`/recipe/${recipe.id}`);
  await page.getByRole("button", { name: "Tags bearbeiten" }).click();
  const dialog = page.getByRole("dialog");
  await expect(dialog).toBeVisible();
  await expect(dialog.locator("a[data-recipe-tag]")).toHaveCount(0);
  await expect(dialog.locator("[data-tag-remove]")).toHaveCount(2);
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

test("dialog closes refresh detail tags and reopening loads fresh data with an empty search", async ({
  page,
  request,
  basicRecipe: recipe,
}) => {
  const tag = await findOrCreateTag(request, "COURSE", "E2E Frisch");
  await page.goto(`/recipe/${recipe.id}`);
  const dialog = await openTagDialog(page);
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  await search.fill("Frisch");
  await expectTagQuery(dialog, "Frisch");
  await expect(tagOptions(dialog)).toHaveCount(1);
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
  await expect(search).toHaveValue("");
  await expect(
    dialog.getByRole("button", { name: `${tag.name} entfernen` }),
  ).toBeVisible();
  const detailBeforeClose = await page.locator("#recipe-tags").elementHandle();
  const secondReload = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === `/recipe/${recipe.id}/tags` &&
      response.request().method() === "GET" &&
      !new URL(response.url()).searchParams.has("edit"),
  );
  await dialog.getByRole("button", { name: "Schließen" }).click();
  await expect(dialog).toBeHidden();
  expect((await secondReload).status()).toBe(200);
  await expect
    .poll(() => detailBeforeClose.evaluate((element) => element.isConnected))
    .toBe(false);
  await openTagDialog(page);
  const thirdReload = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === `/recipe/${recipe.id}/tags` &&
      response.request().method() === "GET" &&
      !new URL(response.url()).searchParams.has("edit"),
  );
  await page.mouse.click(1, 1);
  await expect(dialog).toBeHidden();
  expect((await thirdReload).status()).toBe(200);
});

test("single-result click and Enter clear search; multi-result click preserves it", async ({
  page,
  request,
  basicRecipe: recipe,
}) => {
  for (const name of ["E2E Einzig", "E2E Paar Eins", "E2E Paar Zwei"]) {
    await findOrCreateTag(request, "COURSE", name);
  }
  await page.goto(`/recipe/${recipe.id}`);
  const dialog = await openTagDialog(page);
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  const options = tagOptions(dialog);
  await dialog.evaluate((element) => {
    window.testTagDialog = element;
    window.testTagSearch = element.querySelector("#recipe-tag-search");
  });

  await search.fill("e2e einzig");
  await expectTagQuery(dialog, "e2e einzig");
  await expect(options).toHaveCount(1);
  await options.first().click();
  await expect(
    dialog.getByRole("button", { name: "E2E Einzig entfernen" }),
  ).toBeVisible();
  await expect(search).toHaveValue("");
  await expect(search).toBeFocused();
  await expect(
    dialog.getByRole("button", { name: "E2E Einzig", exact: true }),
  ).toHaveCount(0);

  await search.fill("E2E Paar");
  await expectTagQuery(dialog, "E2E Paar");
  await expect(options).toHaveCount(2);
  await search.press("Enter");
  await expect(dialog.locator("[data-tag-remove]")).toHaveCount(1);
  await dialog
    .getByRole("button", { name: "E2E Paar Eins", exact: true })
    .click();
  await expect(
    dialog.getByRole("button", { name: "E2E Paar Eins entfernen" }),
  ).toBeVisible();
  await expect(search).toHaveValue("E2E Paar");
  await expect(options).toHaveCount(1);
  await expect(options).toHaveText("E2E Paar Zwei");
  await expect(search).toBeEnabled();
  await search.press("Enter");
  await expect(
    dialog.getByRole("button", { name: "E2E Paar Zwei entfernen" }),
  ).toBeVisible();
  await expect(search).toHaveValue("");
  await expect(search).toBeFocused();
  await dialog.getByRole("button", { name: "E2E Paar Zwei entfernen" }).click();
  await expect(
    dialog.getByRole("button", { name: "E2E Paar Zwei entfernen" }),
  ).toHaveCount(0);
  expect(
    await dialog.evaluate(
      (element) =>
        element === window.testTagDialog &&
        element.querySelector("#recipe-tag-search") === window.testTagSearch,
    ),
  ).toBe(true);
});
