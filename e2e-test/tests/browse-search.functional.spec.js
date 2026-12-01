import {
  test as base,
  expect,
  graphql,
  waitForRecipeIndexed,
} from "./fixtures.js";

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

const sortByValues = {
  ratingCount: "rating_count:desc,rating_average:desc,recipe_id_sort:asc",
  nameAsc: "name_sort:asc,recipe_id_sort:asc",
  nameDesc: "name_sort:desc,recipe_id_sort:asc",
  newest: "created_at:desc,recipe_id_sort:asc",
  updated: "updated_at:desc,recipe_id_sort:asc",
};

test("German name keys preserve names and use IDs to break ties", async ({
  page,
  request,
}) => {
  const marker = `sortprobe${crypto.randomUUID().replaceAll("-", "")}`;
  const names = [
    "Zwiebel",
    "Straße",
    "Ölsuppe",
    "Banane",
    "Strasse",
    "Äpfelsuppe",
    "Apfel",
  ];
  const recipes = [];
  for (const name of names) {
    const { createRecipe } = await graphql(
      request,
      "mutation($value: RecipeInput!) { createRecipe(value: $value) { id name createdAt } }",
      { value: { name, method: marker } },
    );
    recipes.push(createRecipe);
  }
  for (const recipe of recipes) await waitForRecipeIndexed(request, recipe.id);
  const tied = recipes
    .filter((recipe) => ["Strasse", "Straße"].includes(recipe.name))
    .sort((left, right) => left.id.localeCompare(right.id))
    .map((recipe) => recipe.name);
  await page.goto(
    `/?q=${marker}&sort_by=${encodeURIComponent(sortByValues.nameAsc)}`,
  );
  const titles = page.locator("main recipe-tile-component [slot=title]");
  await expect(titles).toHaveText([
    "Apfel",
    "Äpfelsuppe",
    "Banane",
    "Ölsuppe",
    ...tied,
    "Zwiebel",
  ]);
  await page
    .getByLabel("Sortieren nach", { exact: true })
    .selectOption(sortByValues.nameDesc);
  await expect(titles).toHaveText([
    "Zwiebel",
    ...tied,
    "Ölsuppe",
    "Banane",
    "Äpfelsuppe",
    "Apfel",
  ]);
  await page
    .getByLabel("Sortieren nach", { exact: true })
    .selectOption(sortByValues.newest);
  await expect(titles).toHaveText([...names].reverse());
});
