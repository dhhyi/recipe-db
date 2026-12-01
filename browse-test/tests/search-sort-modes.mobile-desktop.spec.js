import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  initialBrowse,
  searchResults,
} from "./browse-search.helpers.js";
import { controls, identity } from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

test.beforeEach(async ({ page }) => {
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
});

test("automatic sorting, titles and headings follow the current query", async ({
  page,
  graphqlMocks,
}) => {
  const name = "Recipe sorting";
  await graphqlMocks.add([
    ...initialBrowse(),
    browseServices(),
    searchResults(name, 1, 1, ["sorting"]),
    browseServices(),
    searchResults(name, 1, 1, ["sorting"]),
    controls("owner"),
    identity("owner"),
    browseServices(),
    searchResults("*", 1, 0, []),
  ]);
  await page.goto("/");
  const sort = page.getByLabel("Sortieren nach", { exact: true });
  const search = page.getByRole("searchbox");
  await expect(sort.locator("option:checked")).toHaveText("Automatisch");
  await expect(page).toHaveTitle("Alle Rezepte | RezeptDB");
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Alle Rezepte",
  );
  await search.fill(name);
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-query",
    name,
  );
  await expect(sort.locator("option:checked")).toHaveText("Automatisch");
  await expect(page).toHaveTitle(`1 Rezept für '${name}' | RezeptDB`);
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    `1 Rezept für '${name}'`,
  );
  await expect(page.locator("#browse-metadata")).toHaveText(
    "1 Rezept gefunden.",
  );
  await page.reload();
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    `1 Rezept für '${name}'`,
  );
  await search.fill("");
  await search.press("Enter");
  await expect(page).toHaveURL("/");
  await expect(sort.locator("option:checked")).toHaveText("Automatisch");
  await expect(page).toHaveTitle("Alle Rezepte | RezeptDB");
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Alle Rezepte",
  );
});

test("explicit relevance survives an empty query and reload", async ({
  page,
  graphqlMocks,
}) => {
  const name = "Recipe sorting";
  const sortBy = "_text_match:desc,created_at:desc,recipe_id_sort:asc";
  await graphqlMocks.add([
    browseServices(),
    searchResults("*", 1, 0, [], sortBy),
    controls("owner"),
    identity("owner"),
    browseServices(),
    searchResults(name, 1, 1, ["sorting"], sortBy),
    browseServices(),
    searchResults("*", 1, 0, [], sortBy),
    browseServices(),
    searchResults("*", 1, 0, [], sortBy),
    controls("owner"),
    identity("owner"),
  ]);
  await page.goto(`/?sort_by=${encodeURIComponent(sortBy)}`);
  const search = page.getByRole("searchbox");
  const sort = page.getByLabel("Sortieren nach", { exact: true });
  await expect(sort).toHaveValue(sortBy);
  await search.fill(name);
  await search.press("Enter");
  await expect(page.locator("#browse-metadata")).toHaveAttribute(
    "data-query",
    name,
  );
  await expect(sort).toHaveValue(sortBy);
  expect(new URL(page.url()).searchParams.get("sort_by")).toBe(sortBy);
  await search.fill("   ");
  await search.press("Enter");
  await expect(page).toHaveURL(`/?sort_by=${encodeURIComponent(sortBy)}`);
  await expect(sort).toHaveValue(sortBy);
  await page.reload();
  await expect(search).toHaveValue("");
  await expect(sort).toHaveValue(sortBy);
});
