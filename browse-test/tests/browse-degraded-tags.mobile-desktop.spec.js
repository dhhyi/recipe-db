import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { controls, detail, identity } from "./degraded.helpers.js";
import { tagCategory, tagCategories } from "./tag-category-mocks.js";

test("an unavailable search never displays unfiltered recipes for a tag filter", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add([
    {
      operationName: "BrowseSearch",
      variables: {
        options: {
          q: "*",
          page: 1,
          per_page: 24,
          filter_by: 'tag_ids:="tag-1"',
        },
        tagId: "tag-1",
        includeTag: true,
      },
      response: {
        data: { ratingsOnline: false, searchRecipes: null, tag: null },
        errors: [
          {
            message: "Search unavailable",
            path: ["searchRecipes"],
            extensions: {
              code: "service-unavailable",
              status: 503,
              service: "search",
            },
          },
        ],
      },
    },
    identity("owner"),
  ]);
  const response = await page.goto(
    `/?filter_by=${encodeURIComponent('tag_ids:="tag-1"')}`,
  );
  expect(response.status()).toBe(424);
  await expect(page.locator("main .feedback.error")).toHaveText(
    "Suchfilter konnten nicht angewendet werden.",
  );
  await expect(page.locator("[data-recipe-id]")).toHaveCount(0);
  await expect(
    page.getByText("Suche nicht verfügbar. Alle Rezepte werden angezeigt."),
  ).toHaveCount(0);
});

test("failed tag reload retains the last confirmed assignment and uncertainty", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const confirmed = {
    id: "confirmed",
    name: "E2E Bestätigt",
    category: tagCategory("course"),
  };
  const uncertain = {
    id: "uncertain",
    name: "E2E Ungewiss",
    category: tagCategory("course"),
  };
  const initial = detail(id, "owner");
  initial[0].response.data.tagCategories = tagCategories;
  initial[0].response.data.recipe.tags = [confirmed];
  initial[0].response.errors = initial[0].response.errors.filter(
    (error) => error.path[0] !== "tagCategories" && error.path[1] !== "tags",
  );
  initial[1].response.data.tagCategories = tagCategories;
  initial[1].response.data.recipe.tags = [confirmed];
  delete initial[1].response.errors;
  const assignments = () => ({
    operationName: "RecipeTags",
    variables: { id },
    response: {
      data: {
        maintenance: false,
        tagCategories,
        myCapabilities: { role: "owner", canManageRecipes: true },
        recipe: { id, tags: [confirmed] },
      },
    },
  });
  const emptySearch = () => ({
    operationName: "SearchTags",
    variables: { query: "", excludedTagIds: [confirmed.id] },
    response: { data: { searchTags: [uncertain] } },
  });
  await graphqlMocks.add([
    ...initial,
    controls("owner", true),
    identity("owner"),
    assignments(),
    assignments(),
    emptySearch(),
    assignments(),
    {
      operationName: "SearchTags",
      variables: { query: "E2E Ungewiss", excludedTagIds: [confirmed.id] },
      response: { data: { searchTags: [uncertain] } },
    },
  ]);
  const lazyResponses = ["inspirations", "similar"].map((suffix) =>
    page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
    ),
  );
  await page.goto(`/recipe/${id}`);
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  await Promise.all(lazyResponses);
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await page.getByRole("button", { name: "Tags bearbeiten" }).click();
  const dialog = page.locator("#recipe-tags-dialog");
  await expect(dialog).toBeVisible();
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  await expect(dialog.locator("#recipe-tag-options > ul")).toHaveAttribute(
    "data-query",
    "",
  );
  await search.fill("E2E Ungewiss");
  await expect(dialog.locator("#recipe-tag-options > ul")).toHaveAttribute(
    "data-query",
    "E2E Ungewiss",
  );
  await page.route(`**/recipe/${id}/tags`, async (route) => {
    if (route.request().method() === "POST") return route.abort("failed");
    return route.fallback();
  });
  await dialog.locator("#recipe-tag-options button[type='submit']").click();
  await expect(dialog.locator("[data-tag-feedback]")).toContainText(
    /nicht bestätigt/i,
  );
  await graphqlMocks.add([
    {
      operationName: "RecipeTags",
      variables: { id },
      response: {
        data: {
          maintenance: false,
          tagCategories: null,
          myCapabilities: { role: "owner", canManageRecipes: true },
          recipe: { id, tags: null },
        },
        errors: [
          {
            message: "tags service is unavailable",
            path: ["tagCategories"],
            extensions: {
              code: "service-unavailable",
              status: 503,
              service: "tags",
            },
          },
          {
            message: "tags service is unavailable",
            path: ["recipe", "tags"],
            extensions: {
              code: "service-unavailable",
              status: 503,
              service: "tags",
            },
          },
        ],
      },
    },
  ]);
  await page.evaluate(() => {
    window.tagReloadFinished = new Promise((resolve) => {
      const finished = (event) => {
        if (
          event.detail.requestConfig?.elt?.hasAttribute("data-assignment-retry")
        ) {
          document.body.removeEventListener("htmx:afterRequest", finished);
          resolve();
        }
      };
      document.body.addEventListener("htmx:afterRequest", finished);
    });
  });
  const failedReload = page.waitForResponse(
    (response) =>
      new URL(response.url()).pathname === `/recipe/${id}/tags` &&
      new URL(response.url()).searchParams.get("edit") === "1" &&
      response.request().method() === "GET",
  );
  await dialog.getByRole("button", { name: "Tags neu laden" }).click();
  expect((await failedReload).status()).toBeGreaterThanOrEqual(400);
  await page.evaluate(() => window.tagReloadFinished);
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await expect(
    dialog.getByRole("button", { name: `${confirmed.name} entfernen` }),
  ).toBeVisible();
  await expect(dialog.locator("[data-tag-feedback]")).toContainText(
    /nicht bestätigt/i,
  );
  await expect(search).toHaveValue("E2E Ungewiss");
  await expect(dialog.getByRole("button", { name: "Schließen" })).toBeEnabled();
});
