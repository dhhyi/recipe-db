import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { tagCategory } from "./tag-category-mocks.js";
import {
  assignments,
  emptyTagSearch,
  searchTags,
  setupTagRecipe,
  openTagDialog,
  tagOptions,
  expectTagQuery,
} from "./tag-editor.helpers.js";

test("ranked search excludes assigned tags, reports failures and retries", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const tag = (id, name) => ({ id, name, category: tagCategory("course") });
  const assigned = tag("assigned", "Zitronensaft");
  const first = tag("first", "Zitronen");
  const second = tag("second", "Zitronenkuchen");
  await setupTagRecipe(page, graphqlMocks, id, [assigned]);
  await graphqlMocks.add([
    assignments(id, [assigned]),
    assignments(id, [assigned]),
    emptyTagSearch([first, second], [assigned]),
  ]);
  const dialog = await openTagDialog(page);
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  await expect(tagOptions(dialog)).toHaveText([first.name, second.name]);
  await graphqlMocks.add([
    assignments(id, [assigned]),
    searchTags("zitron", [second, first], [assigned]),
  ]);
  await search.fill("zitron");
  await expectTagQuery(dialog, "zitron");
  await expect(tagOptions(dialog)).toHaveText([second.name, first.name]);

  const failure = searchTags("fehler", [], [assigned]);
  failure.response = {
    data: { searchTags: null },
    errors: [
      {
        message: "search unavailable",
        path: ["searchTags"],
        extensions: {
          code: "service-unavailable",
          status: 503,
          service: "search",
        },
      },
    ],
  };
  await graphqlMocks.add([assignments(id, [assigned]), failure]);
  await search.fill("fehler");
  await expect(dialog.getByRole("alert")).toContainText(
    "Tag-Auswahl konnte nicht geladen werden.",
  );
  await expect(dialog.getByText("Keine passenden Tags gefunden.")).toHaveCount(
    0,
  );
  await expect(
    dialog.getByRole("button", { name: "Zitronensaft entfernen" }),
  ).toBeVisible();
  await graphqlMocks.add([
    assignments(id, [assigned]),
    searchTags("fehler", [], [assigned]),
  ]);
  await dialog
    .getByRole("button", { name: "Tag-Auswahl erneut laden" })
    .click();
  await expect(
    dialog.getByText("Keine passenden Tags gefunden."),
  ).toBeVisible();
});

test("empty search retries an unavailable index and preserves returned order", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const first = {
    id: "first",
    name: "Zitronen",
    category: tagCategory("course"),
  };
  const second = {
    id: "second",
    name: "Apfel",
    category: tagCategory("course"),
  };
  await setupTagRecipe(page, graphqlMocks, id);
  const failure = searchTags("", []);
  failure.response = {
    data: { searchTags: null },
    errors: [
      {
        message: "search unavailable",
        path: ["searchTags"],
        extensions: {
          code: "service-unavailable",
          status: 503,
          service: "search",
        },
      },
    ],
  };
  await graphqlMocks.add([assignments(id), assignments(id), failure]);
  const dialog = await openTagDialog(page);
  await expect(dialog.getByRole("alert")).toContainText(
    "Tag-Auswahl konnte nicht geladen werden.",
  );
  await graphqlMocks.add([assignments(id), searchTags("", [first, second])]);
  await dialog
    .getByRole("button", { name: "Tag-Auswahl erneut laden" })
    .click();
  await expect(tagOptions(dialog)).toHaveText([first.name, second.name]);
});

test("a delayed older search cannot replace newer results", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const first = { id: "first", name: "Alt", category: tagCategory("course") };
  const second = { id: "second", name: "Neu", category: tagCategory("course") };
  await setupTagRecipe(page, graphqlMocks, id);
  await graphqlMocks.add([
    assignments(id),
    assignments(id),
    emptyTagSearch([first, second]),
  ]);
  const dialog = await openTagDialog(page);
  await expect(tagOptions(dialog)).toHaveCount(2);
  let release;
  let started;
  let finished;
  const gate = new Promise((resolve) => (release = resolve));
  const pending = new Promise((resolve) => (started = resolve));
  const completed = new Promise((resolve) => (finished = resolve));
  await page.route(`**/recipe/${id}/tags/options**`, async (route) => {
    if (new URL(route.request().url()).searchParams.get("q") !== "alt") {
      return route.fallback();
    }
    const response = await route.fetch();
    started();
    await gate;
    await route.fulfill({ response }).catch(() => {});
    finished();
  });
  try {
    const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
    await graphqlMocks.add([assignments(id), searchTags("alt", [first])]);
    await search.fill("alt");
    await pending;
    await graphqlMocks.add([assignments(id), searchTags("neu", [second])]);
    await search.fill("neu");
    await expectTagQuery(dialog, "neu");
    await expect(tagOptions(dialog)).toHaveText([second.name]);
    release();
    await completed;
    await expect(tagOptions(dialog)).toHaveText([second.name]);
  } finally {
    release();
  }
});
