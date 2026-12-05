import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import {
  assignments,
  emptyTagSearch,
  setupTagRecipe,
  openTagDialog,
  closeTagDialog,
} from "./tag-editor.helpers.js";
import { tagCategory } from "./tag-category-mocks.js";

test.use({ reducedMotion: "reduce" });

test("detail tags navigate by exact ID while edit mode has only removal controls", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const tag = {
    id: "detail-course",
    category: tagCategory("course"),
    name: "E2E Filter Identität",
  };
  const tags = [
    tag,
    { ...tag, id: "detail-cuisine", category: tagCategory("cuisine") },
  ];
  const filterBy = `tag_ids:="${tag.id}"`;
  const filtered = searchResults("*", 1, 1, [id]);
  filtered.variables.options.filter_by = filterBy;
  filtered.variables.tagId = tag.id;
  filtered.variables.includeTag = true;
  filtered.response.data.tag = tag;
  await setupTagRecipe(page, graphqlMocks, id, tags);
  await graphqlMocks.add([
    assignments(id, tags),
    assignments(id, tags),
    emptyTagSearch(tags, tags),
    assignments(id, tags),
    browseServices(),
    filtered,
    controls("owner"),
    identity("owner"),
  ]);
  const dialog = await openTagDialog(page);
  await expect(dialog.locator("[data-tag-remove]")).toHaveCount(2);
  await expect(dialog.locator("a[data-recipe-tag]")).toHaveCount(0);
  await closeTagDialog(page, dialog, id);
  await expect(page.locator("#recipe-tags a[data-recipe-tag]")).toHaveCount(2);
  await expect(
    page.getByRole("link", { name: `Küche: ${tag.name}`, exact: true }),
  ).toBeVisible();
  await page.getByRole("link", { name: `Gang: ${tag.name}` }).click();
  expect(new URL(page.url()).searchParams.get("filter_by")).toBe(filterBy);
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    `Suchergebnisse für Tag „${tag.name}“`,
  );
});
