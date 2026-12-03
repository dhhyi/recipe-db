import { expect, test } from "./graphql-mocks.js";
import {
  browseServices,
  manualSentinel,
  searchResults,
} from "./browse-search.helpers.js";
import { controls, identity } from "./degraded.helpers.js";

test.use({ reducedMotion: "reduce" });

const course = 'tag_ids:="course-tag"';
const cuisine = 'tag_ids:="cuisine-tag"';
const matches = Array.from({ length: 25 }, (_, index) => `match-${index}`);

for (const { name, filterBy, query, ids, found, heading } of [
  {
    name: "AND tag expression",
    filterBy: `${course} && ${cuisine}`,
    query: "",
    ids: [matches[0]],
    found: 1,
    heading: "Gefilterte Suchergebnisse",
  },
  {
    name: "OR tag expression",
    filterBy: `${course} || ${cuisine}`,
    query: "",
    ids: [...matches.slice(0, 23), "unrelated"],
    found: 26,
    heading: "Gefilterte Suchergebnisse",
  },
  {
    name: "ID filter and text query",
    filterBy: `id:=${matches[0]}`,
    query: "E2E Milchreis",
    ids: [matches[0]],
    found: 1,
    heading: "1 Rezept für 'E2E Milchreis'",
  },
]) {
  test(`native filter URLs preserve ${name}`, async ({
    page,
    graphqlMocks,
  }) => {
    await manualSentinel(page);
    await page.addInitScript(() => {
      document.startViewTransition = undefined;
    });
    const results = searchResults(query || "*", 1, found, ids);
    results.variables.options.filter_by = filterBy;
    await graphqlMocks.add([
      browseServices(),
      results,
      controls("owner"),
      identity("owner"),
    ]);
    const parameters = new URLSearchParams({ filter_by: filterBy });
    if (query) parameters.set("q", query);
    await page.goto(`/?${parameters}`);
    await expect(page.getByRole("heading", { level: 1 })).toHaveText(heading);
    await expect(
      page.getByRole("searchbox", { name: "Rezepte suchen" }),
    ).toHaveValue(query);
    await expect(page.locator("#browse-metadata")).toHaveAttribute(
      "data-found",
      String(found),
    );
    await expect(page.locator("[data-recipe-id]")).toHaveCount(ids.length);
    expect(
      await page
        .locator("[data-recipe-id]")
        .evaluateAll((cards) => cards.map((card) => card.dataset.recipeId)),
    ).toEqual(ids);
    const url = new URL(page.url());
    expect(url.searchParams.get("filter_by")).toBe(filterBy);
    expect(url.searchParams.get("q")).toBe(query || null);
  });
}
