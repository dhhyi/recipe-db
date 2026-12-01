import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  initialBrowse,
  searchResults,
} from "./browse-search.helpers.js";
import { controls, identity } from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

test("search retains explicit sorting, focus and composition state", async ({
  page,
  graphqlMocks,
}) => {
  const sortBy = "rating_average:desc,rating_count:desc,recipe_id_sort:asc";
  const recipe = { id: "composition-recipe", name: "E2E Milchreis" };
  const match = searchResults(recipe.name, 1, 1, [recipe.id], sortBy);
  match.response.data.searchRecipes.recipes[0].name = recipe.name;
  await graphqlMocks.add([
    ...initialBrowse(),
    browseServices(),
    searchResults("*", 1, 0, [], sortBy),
    browseServices(),
    match,
    browseServices(),
    searchResults("Unfertige Eingabe", 1, 0, [], sortBy),
    browseServices(),
    searchResults("*", 1, 0, [], sortBy),
    browseServices(),
    searchResults("*", 1, 0, [], sortBy),
    controls("owner"),
    identity("owner"),
  ]);
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
  const sentQueries = [];
  page.on("request", (request) => {
    const url = new URL(request.url());
    if (url.pathname === "/" && request.headers()["hx-request"] === "true")
      sentQueries.push(url.searchParams.get("q"));
  });
  await page.goto("/");
  const search = page.getByRole("searchbox", { name: "Rezepte suchen" });
  const sort = page.getByLabel("Sortieren nach", { exact: true });
  await expect(search).toBeVisible();
  await expect(sort).toBeVisible();
  await sort.selectOption(sortBy);
  await expect(page).toHaveURL(`/?sort_by=${encodeURIComponent(sortBy)}`);

  await search.fill(recipe.name);
  await expect(page).toHaveURL(
    `/?q=${encodeURIComponent(recipe.name).replaceAll("%20", "+")}&sort_by=${encodeURIComponent(sortBy)}`,
  );
  await expect(search).toBeFocused();
  await expect(page).toHaveTitle(`1 Rezept für '${recipe.name}' | RezeptDB`);
  await expect(
    page.getByRole("link", { name: `Rezept ${recipe.name}`, exact: true }),
  ).toBeVisible();
  await search.evaluate((input) => input.setSelectionRange(3, 8));
  await expect
    .poll(() =>
      search.evaluate((input) => [input.selectionStart, input.selectionEnd]),
    )
    .toEqual([3, 8]);

  // An already scheduled debounce must not submit an unfinished composition.
  const beforeComposition = sentQueries.length;
  await search.fill("pending");
  await search.evaluate((input) => {
    input.dispatchEvent(
      new CompositionEvent("compositionstart", { bubbles: true }),
    );
    input.value = "Unfertige Eingabe";
    input.dispatchEvent(
      new InputEvent("input", { bubbles: true, isComposing: true }),
    );
  });
  await page.waitForTimeout(400);
  expect(sentQueries).toHaveLength(beforeComposition);
  await search.press("Enter");
  expect(new URL(page.url()).searchParams.get("q")).toBe(recipe.name);
  expect(sentQueries).toHaveLength(beforeComposition);
  await search.evaluate((input) =>
    input.dispatchEvent(
      new CompositionEvent("compositionend", { bubbles: true }),
    ),
  );
  await search.press("Enter");
  await expect(page).toHaveURL(
    `/?q=Unfertige+Eingabe&sort_by=${encodeURIComponent(sortBy)}`,
  );
  await expect(
    page.getByText("Keine Rezepte gefunden.", { exact: true }),
  ).toBeVisible();
  await page.waitForTimeout(400);
  expect(sentQueries.slice(beforeComposition)).toEqual(["Unfertige Eingabe"]);
  await search.fill("");
  await search.press("Enter");
  await expect(page).toHaveURL(`/?sort_by=${encodeURIComponent(sortBy)}`);
  await page.reload();
  await expect(sort).toHaveValue(sortBy);
  await expect(search).toHaveValue("");
  await expect(page.locator("[data-add-recipe]")).toHaveCount(1);
});
