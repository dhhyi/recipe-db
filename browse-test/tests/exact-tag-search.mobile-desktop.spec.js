import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { tagCategory } from "./tag-category-mocks.js";

test.use({ reducedMotion: "reduce" });

test("exact-tag search preserves pagination, sorting, history, and text replacement", async ({
  page,
  graphqlMocks,
}) => {
  const tag = {
    id: "exact-tag",
    category: tagCategory("course"),
    name: "E2E Filter Identität",
  };
  const otherTag = {
    ...tag,
    id: "other-category",
    category: tagCategory("cuisine"),
  };
  const filterBy = `tag_ids:="${tag.id}"`;
  const sortBy = "rating_average:desc,rating_count:desc,recipe_id_sort:asc";
  const matches = Array.from({ length: 25 }, (_, index) => `exact-${index}`);
  const unrelated = "other-category-recipe";
  const all = [...matches, unrelated];
  const overview = searchResults("*", 1, 26, all.toReversed().slice(0, 24));
  for (const recipe of overview.response.data.searchRecipes.recipes) {
    recipe.tags = [recipe.id === unrelated ? otherTag : tag];
  }
  const inventory = {
    operationName: "TagInventory",
    variables: {},
    response: { data: { tags: [tag, otherTag] } },
  };
  const filtered = (page, sort = "") => {
    const result = searchResults(
      "*",
      page,
      25,
      page === 1 ? matches.slice(0, 24) : matches.slice(24),
      sort,
    );
    result.variables.options.filter_by = filterBy;
    return result;
  };
  const root = [
    browseServices(),
    overview,
    controls("owner"),
    identity("owner"),
  ];
  const sorted = [
    browseServices(),
    inventory,
    filtered(1, sortBy),
    controls("owner"),
    identity("owner"),
  ];
  await graphqlMocks.add([
    ...root,
    browseServices(),
    inventory,
    filtered(1),
    controls("owner"),
    identity("owner"),
    browseServices(),
    inventory,
    filtered(2),
    browseServices(),
    inventory,
    filtered(1, sortBy),
    ...sorted,
    ...root,
    ...sorted,
    browseServices(),
    searchResults("E2E Milchreis", 1, 26, all.slice(0, 24), sortBy),
    browseServices(),
    searchResults("E2E Milchreis", 2, 26, all.slice(24), sortBy),
  ]);
  await manualSentinel(page);
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
  const append = async () => {
    await expect(page.locator(".htmx-settling")).toHaveCount(0);
    await page.evaluate(() => window.triggerBrowseSentinel());
  };
  await page.goto("/");
  await page
    .locator(`[data-recipe-id="${matches.at(-1)}"] [data-recipe-tag]`)
    .click();
  const url = new URL(page.url());
  expect(url.pathname).toBe("/");
  expect(url.searchParams.get("filter_by")).toBe(filterBy);
  for (const parameter of ["q", "page", "sort_by"]) {
    expect(url.searchParams.has(parameter)).toBe(false);
  }
  const search = page.getByRole("searchbox", { name: "Rezepte suchen" });
  const heading = page.getByRole("heading", { level: 1 });
  const metadata = page.locator("#browse-metadata");
  const cards = page.locator("[data-recipe-id]");
  await expect(search).toHaveValue("");
  await expect(heading).toHaveText(`Suchergebnisse für Tag „${tag.name}“`);
  await expect(metadata).toHaveAttribute("data-found", "25");
  await expect(cards).toHaveCount(24);
  const firstPageIDs = await cards.evaluateAll((elements) =>
    elements.map((element) => element.dataset.recipeId),
  );
  expect(firstPageIDs.every((id) => matches.includes(id))).toBe(true);
  expect(firstPageIDs).not.toContain(unrelated);
  await append();
  await expect(cards).toHaveCount(25);
  await expect(page).toHaveURL(/[?&]filter_by=.*[?&]page=2/);
  const allIDs = await cards.evaluateAll((elements) =>
    elements.map((element) => element.dataset.recipeId),
  );
  expect(new Set(allIDs).size).toBe(25);
  expect(allIDs.toSorted()).toEqual(matches.toSorted());
  const sort = page.getByLabel("Sortieren nach", { exact: true });
  await sort.selectOption(sortBy);
  await expect
    .poll(() => new URL(page.url()).searchParams.get("sort_by"))
    .toBe(sortBy);
  expect(new URL(page.url()).searchParams.get("filter_by")).toBe(filterBy);
  await expect(search).toHaveValue("");
  await expect(metadata).toHaveAttribute("data-page", "1");
  await page.reload();
  expect(new URL(page.url()).searchParams.get("filter_by")).toBe(filterBy);
  await expect(heading).toHaveText(`Suchergebnisse für Tag „${tag.name}“`);
  await expect(sort).toHaveValue(sortBy);
  await page.goBack();
  await expect(page).toHaveURL("/");
  await expect(cards).toHaveCount(24);
  await page.goForward();
  await expect(page).toHaveURL(/[?&]filter_by=/);
  await expect(heading).toHaveText(`Suchergebnisse für Tag „${tag.name}“`);
  await search.fill("E2E Milchreis");
  await expect(page).toHaveURL(/q=E2E\+Milchreis/);
  expect(new URL(page.url()).searchParams.has("filter_by")).toBe(false);
  await expect(metadata).toHaveAttribute("data-query", "E2E Milchreis");
  await expect(metadata).toHaveAttribute("data-found", "26");
  await expect(cards).toHaveCount(24);
  await append();
  await expect(cards).toHaveCount(26);
  await expect(page.locator(`[data-recipe-id="${unrelated}"]`)).toBeVisible();
});
