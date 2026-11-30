import { test, expect, graphql, waitForRecipeIndexed } from "./fixtures.js";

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
      'mutation { createTag(category: COURSE, name: "E2E Similarity") { id name } }',
    );
    tag = createTag;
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
});
