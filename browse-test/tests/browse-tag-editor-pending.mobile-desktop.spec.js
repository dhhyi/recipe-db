import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { tagCategory } from "./tag-category-mocks.js";
import {
  assignments,
  emptyTagSearch,
  searchTags,
  addTag,
  removeTag,
  setupTagRecipe,
  openTagDialog,
  closeTagDialog,
  tagOptions,
  expectTagQuery,
} from "./tag-editor.helpers.js";

test.use({
  reducedMotion: "reduce",
});
test.beforeEach(async ({ page }) => {
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
});

test("closing during a delayed editor load prevents stale data on reopen", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const tag = {
    id: "late",
    category: tagCategory("course"),
    name: "E2E Verspätet",
  };
  await setupTagRecipe(page, graphqlMocks, id);
  await graphqlMocks.add([
    assignments(id),
    assignments(id, [tag]),
    assignments(id, [tag]),
    assignments(id, [tag]),
    emptyTagSearch([tag], [tag]),
  ]);
  let releaseEditor;
  let editorStarted;
  let editorFinished;
  let releaseDetail;
  let detailStarted;
  let originalRequest;
  const editorGate = new Promise((resolve) => (releaseEditor = resolve));
  const editorPending = new Promise((resolve) => (editorStarted = resolve));
  const editorDone = new Promise((resolve) => (editorFinished = resolve));
  const detailGate = new Promise((resolve) => (releaseDetail = resolve));
  const detailPending = new Promise((resolve) => (detailStarted = resolve));
  let delayEditor = true;
  let delayDetail = true;
  await page.route(
    (url) => url.pathname === `/recipe/${id}/tags`,
    async (route) => {
      if (route.request().method() !== "GET") return route.fallback();
      const url = new URL(route.request().url());
      if (url.searchParams.get("edit") === "1" && delayEditor) {
        delayEditor = false;
        originalRequest = route.request();
        const response = await route.fetch();
        expect(response.status()).toBe(200);
        expect(await response.text()).not.toContain(`${tag.name} entfernen`);
        editorStarted();
        await editorGate;
        await route.fulfill({ response });
        editorFinished();
        return;
      }
      if (!url.searchParams.has("edit") && delayDetail) {
        delayDetail = false;
        detailStarted();
        await detailGate;
      }
      await route.fallback();
    },
  );
  try {
    const dialog = await openTagDialog(page);
    await editorPending;
    const aborted = page.waitForEvent(
      "requestfailed",
      (request) => request === originalRequest,
    );
    await dialog.getByRole("button", { name: "Schließen" }).click();
    await detailPending;
    await aborted;
    await expect(dialog).toBeHidden();
    await expect(
      page.getByRole("button", { name: "Tags bearbeiten" }),
    ).toBeDisabled();
    releaseDetail();
    await expect(page.locator("#recipe-tags [data-recipe-tag]")).toHaveText(
      tag.name,
    );
    await openTagDialog(page);
    await expect(
      dialog.getByRole("button", { name: `${tag.name} entfernen` }),
    ).toBeVisible();
    releaseEditor();
    await editorDone;
    await expect(
      dialog.getByRole("button", { name: `${tag.name} entfernen` }),
    ).toBeVisible();
    await expect(
      dialog.getByRole("searchbox", { name: "Tag suchen" }),
    ).toHaveValue("");
    await expect(
      dialog.getByText("Keine passenden Tags gefunden."),
    ).toBeVisible();
  } finally {
    releaseEditor();
    releaseDetail();
  }
});

test("saving blocks dismissal and competing changes without changing the backdrop", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const tag = {
    id: "slow",
    category: tagCategory("course"),
    name: "E2E Langsam",
  };
  await setupTagRecipe(page, graphqlMocks, id);
  await graphqlMocks.add([
    assignments(id),
    assignments(id),
    emptyTagSearch([tag]),
    assignments(id),
    searchTags(tag.name, [tag]),
    assignments(id),
    addTag(id, tag.id),
    assignments(id, [tag]),
    assignments(id, [tag]),
    emptyTagSearch([tag], [tag]),
    assignments(id, [tag]),
    removeTag(id, tag.id),
    assignments(id),
    assignments(id),
    emptyTagSearch([tag]),
  ]);
  const dialog = await openTagDialog(page);
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  await search.fill(tag.name);
  await expectTagQuery(dialog, tag.name);
  await expect(tagOptions(dialog)).toHaveCount(1);
  const mutationSource = await tagOptions(dialog).first().elementHandle();
  const appearance = () =>
    dialog.evaluate((element) => {
      const { x, y, width, height } = element.getBoundingClientRect();
      return {
        bounds: [x, y, width, height],
        backdrop: getComputedStyle(element, "::backdrop").backgroundColor,
      };
    });
  const before = await appearance();
  let release;
  let started;
  const gate = new Promise((resolve) => (release = resolve));
  const pending = new Promise((resolve) => (started = resolve));
  await page.route(`**/recipe/${id}/tags`, async (route) => {
    if (route.request().method() !== "POST") return route.fallback();
    started();
    await gate;
    await route.fallback();
  });
  try {
    await tagOptions(dialog).first().click();
    await pending;
    await expect(dialog).toHaveAttribute("closedby", "none");
    await expect(
      dialog.getByRole("button", { name: "Schließen" }),
    ).toBeDisabled();
    await expect(tagOptions(dialog).first()).toBeDisabled();
    await page.keyboard.press("Escape");
    await page.mouse.click(1, 1);
    await expect(dialog).toBeVisible();
    const during = await appearance();
    expect(during.backdrop).toBe(before.backdrop);
    during.bounds.forEach((value, index) =>
      expect(value).toBeCloseTo(before.bounds[index], 0),
    );
  } finally {
    release();
  }
  await expect(
    dialog.getByRole("button", { name: `${tag.name} entfernen` }),
  ).toBeVisible();
  await expect(dialog).toHaveAttribute("closedby", "any");
  await expect(dialog.getByRole("button", { name: "Schließen" })).toBeEnabled();
  await expect
    .poll(() => mutationSource.evaluate((element) => element.isConnected))
    .toBe(false);
  const after = await appearance();
  expect(after.backdrop).toBe(before.backdrop);
  expect(after.bounds[0]).toBeCloseTo(before.bounds[0], 0);
  expect(after.bounds[2]).toBeCloseTo(before.bounds[2], 0);
  await dialog.getByRole("button", { name: `${tag.name} entfernen` }).click();
  await expect(
    dialog.getByRole("button", { name: `${tag.name} entfernen` }),
  ).toHaveCount(0);
  await expect(dialog).toHaveAttribute("closedby", "any");
  await expect(dialog.getByRole("button", { name: "Schließen" })).toBeEnabled();
  await expectTagQuery(dialog, "");
  await expect(tagOptions(dialog)).toHaveText(tag.name);
});

test("uncertain save failure keeps search and confirmed tags, permits retry and close with reduced motion", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const existing = {
    id: "existing",
    category: tagCategory("course"),
    name: "E2E Vorhanden",
  };
  const added = {
    id: "added",
    category: tagCategory("course"),
    name: "E2E Fehler",
  };
  const tags = [existing, added];
  await page.emulateMedia({ reducedMotion: "reduce" });
  await setupTagRecipe(page, graphqlMocks, id, [existing]);
  await graphqlMocks.add([
    assignments(id, [existing]),
    assignments(id, [existing]),
    emptyTagSearch(tags, [existing]),
    assignments(id, [existing]),
    searchTags(added.name, [added], [existing]),
    assignments(id, [existing]),
    addTag(id, added.id),
    assignments(id, tags),
    assignments(id, tags),
    emptyTagSearch(tags, tags),
  ]);
  const dialog = await openTagDialog(page);
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  await search.fill(added.name);
  await expectTagQuery(dialog, added.name);
  await expect(tagOptions(dialog)).toHaveCount(1);
  let fail = true;
  await page.route(`**/recipe/${id}/tags`, (route) => {
    if (route.request().method() === "POST" && fail) {
      fail = false;
      return route.abort("failed");
    }
    return route.fallback();
  });
  await tagOptions(dialog).first().click();
  await expect(dialog.locator("[data-tag-feedback]")).toContainText(
    /nicht bestätigt/i,
  );
  await expect(search).toHaveValue(added.name);
  await expect(
    dialog.getByRole("button", { name: `${existing.name} entfernen` }),
  ).toBeVisible();
  await expect(dialog).toHaveAttribute("closedby", "any");
  await expect(dialog.getByRole("button", { name: "Schließen" })).toBeEnabled();
  await tagOptions(dialog).first().click();
  await expect(
    dialog.getByRole("button", { name: `${added.name} entfernen` }),
  ).toBeVisible();
  await expect(search).toHaveValue("");
  await expect(
    dialog.getByText("Keine passenden Tags gefunden."),
  ).toBeVisible();
  await graphqlMocks.add([assignments(id, tags)]);
  await closeTagDialog(page, dialog, id);
});
