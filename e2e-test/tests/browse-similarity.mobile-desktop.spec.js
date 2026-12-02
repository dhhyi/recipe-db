import { test, expect, graphql, waitForRecipeIndexed } from "./fixtures.js";

test.describe.configure({ timeout: 420_000 });

test("exact-tag similarity matches real indexed recipes", async ({
  page,
  request,
  basicRecipe: source,
}) => {
  const { tags } = await graphql(request, "query { tags { id name } }");
  let tag = tags.find((item) => item.name === "E2E Similarity");
  if (!tag) {
    const { createTag } = await graphql(
      request,
      'mutation { createTag(category: "course", name: "E2E Similarity") { id name } }',
    );
    tag = createTag;
  }
  let similarTag = tags.find((item) => item.name === "E2E Similarity extra");
  if (!similarTag) {
    const { createTag } = await graphql(
      request,
      'mutation { createTag(category: "course", name: "E2E Similarity extra") { id name } }',
    );
    similarTag = createTag;
  }

  await graphql(
    request,
    "mutation($id: ID!, $tags: [ID!]!) { changeRecipeTags(recipeId: $id, addTagIds: $tags) { id } }",
    { id: source.id, tags: [tag.id] },
  );

  const matches = [];
  for (let index = 1; index <= 3; index += 1) {
    const { createRecipe: recipe } = await graphql(
      request,
      "mutation($value: RecipeInput!) { createRecipe(value: $value) { id name } }",
      {
        value: {
          name: `E2E Similarity ${index}`,
          ingredients: [{ name: "Milchreis" }],
          method: "Gemeinsam kochen.",
        },
      },
    );
    await graphql(
      request,
      "mutation($id: ID!, $tags: [ID!]!) { changeRecipeTags(recipeId: $id, addTagIds: $tags) { id } }",
      { id: recipe.id, tags: [tag.id] },
    );
    await waitForRecipeIndexed(request, recipe.id);
    matches.push(recipe);
  }

  const { createRecipe: decoy } = await graphql(
    request,
    "mutation($value: RecipeInput!) { createRecipe(value: $value) { id name } }",
    {
      value: {
        name: "E2E Similarity non-matching",
        ingredients: [{ name: "Milchreis" }],
        method: "Gemeinsam kochen.",
      },
    },
  );
  await graphql(
    request,
    "mutation($id: ID!, $tags: [ID!]!) { changeRecipeTags(recipeId: $id, addTagIds: $tags) { id } }",
    { id: decoy.id, tags: [similarTag.id] },
  );
  await waitForRecipeIndexed(request, decoy.id);
  await expect
    .poll(
      async () => {
        const { searchRecipes } = await graphql(
          request,
          "query($options: JSON!) { searchRecipes(options: $options) { recipes { id } } }",
          {
            options: {
              q: "*",
              filter_by: `tag_ids:="${similarTag.id}"`,
              per_page: 100,
            },
          },
        );
        return searchRecipes.recipes.map((recipe) => recipe.id);
      },
      { message: "Decoy tag converges in search", timeout: 60_000 },
    )
    .toContain(decoy.id);

  await expect
    .poll(async () => {
      const { similarRecipeIds } = await graphql(
        request,
        "query($id: ID!) { similarRecipeIds(recipeId: $id) }",
        { id: source.id },
      );
      return similarRecipeIds;
    })
    .toEqual(matches.map((recipe) => recipe.id).toSorted());

  await page.goto(`/recipe/${source.id}`);
  await page.evaluate(() =>
    window.scrollTo(0, document.documentElement.scrollHeight),
  );
  await expect(page.locator("#similar-recipes")).toBeVisible();
  await expect
    .poll(async () =>
      page
        .locator("recipe-tile-component[data-recipe-id]")
        .evaluateAll((cards) => cards.map((card) => card.dataset.recipeId)),
    )
    .toEqual(matches.map((recipe) => recipe.id).toSorted());
  await expect(
    page.locator(`recipe-tile-component[data-recipe-id="${decoy.id}"]`),
  ).toHaveCount(0);
});
