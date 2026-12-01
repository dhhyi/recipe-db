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

async function manualSentinel(page) {
  await page.addInitScript(() => {
    const observers = [];
    window.IntersectionObserver = class {
      constructor(callback) {
        this.callback = callback;
        this.targets = new Set();
        observers.push(this);
      }
      observe(target) {
        this.targets.add(target);
      }
      unobserve(target) {
        this.targets.delete(target);
      }
      disconnect() {
        this.targets.clear();
      }
    };
    window.triggerBrowseSentinel = () => {
      for (const observer of observers) {
        observer.callback(
          [...observer.targets].map((target) => ({
            target,
            isIntersecting: true,
          })),
          observer,
        );
      }
    };
  });
}

async function triggerSentinel(page) {
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await page.evaluate(() => window.triggerBrowseSentinel());
}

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

test("custom native sort survives pagination, reload, history, and text edits", async ({
  page,
  searchRecipes,
}) => {
  await manualSentinel(page);
  expect(searchRecipes).toHaveLength(25);
  const sortBy = "rating_average:desc,_text_match:desc,recipe_id_sort:asc";
  const url = new URL("/", process.env.BASE_URL || "http://traefik");
  url.searchParams.set("q", "E2E Suchrezept");
  url.searchParams.set("sort_by", sortBy);
  await page.goto(url.pathname + url.search);

  const sort = page.getByLabel("Sortieren nach", { exact: true });
  const search = page.getByRole("searchbox", { name: "Rezepte suchen" });
  await expect(sort).toHaveValue(sortBy);
  await expect(sort.locator("option:checked")).toHaveText(
    "Benutzerdefinierte Sortierung",
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(24);
  await triggerSentinel(page);
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  expect(new URL(page.url()).searchParams.get("sort_by")).toBe(sortBy);
  await page.reload();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  await expect(sort).toHaveValue(sortBy);

  await page.locator("[data-recipe-id] a[slot=title]").first().click();
  await expect(page).toHaveURL(/\/recipe\//);
  await page.goBack();
  await expect(page).toHaveURL(/sort_by=/);
  expect(new URL(page.url()).searchParams.get("sort_by")).toBe(sortBy);
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  await expect(sort).toHaveValue(sortBy);
  await page.goForward();
  await expect(page).toHaveURL(/\/recipe\//);
  await page.goBack();
  await expect(page.locator("[data-recipe-id]")).toHaveCount(25);
  await expect(sort).toHaveValue(sortBy);

  await search.fill("custom sort query");
  await expect(page).toHaveURL(/q=custom\+sort\+query/);
  expect(new URL(page.url()).searchParams.get("sort_by")).toBe(sortBy);
  await expect(sort).toHaveValue(sortBy);
  await page.reload();
  await expect(search).toHaveValue("custom sort query");
  await expect(sort).toHaveValue(sortBy);
  await expect(sort.locator("option:checked")).toHaveText(
    "Benutzerdefinierte Sortierung",
  );
  await sort.selectOption("");
  await expect
    .poll(() => new URL(page.url()).searchParams.has("sort_by"))
    .toBe(false);
  expect(new URL(page.url()).searchParams.has("sort_by")).toBe(false);
  await expect(sort.locator("option:checked")).toHaveText("Automatisch");
});
