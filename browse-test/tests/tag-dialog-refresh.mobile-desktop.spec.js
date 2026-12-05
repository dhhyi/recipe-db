import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import {
  assignments,
  emptyTagSearch,
  searchTags,
  setupTagRecipe,
  openTagDialog,
  tagOptions,
  expectTagQuery,
} from "./tag-editor.helpers.js";
import { tagCategory } from "./tag-category-mocks.js";

test.use({ reducedMotion: "reduce" });

test("Escape, close button, and light dismiss refresh tags; reopening clears search", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const tag = {
    id: "fresh",
    category: tagCategory("course"),
    name: "E2E Frisch",
  };
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
  await setupTagRecipe(page, graphqlMocks, id);
  const reopened = [
    assignments(id, [tag]),
    assignments(id, [tag]),
    emptyTagSearch([tag], [tag]),
  ];
  await graphqlMocks.add([
    assignments(id),
    assignments(id),
    emptyTagSearch([tag]),
    assignments(id),
    searchTags("Frisch", [tag]),
    assignments(id, [tag]),
    ...reopened,
    assignments(id, [tag]),
    ...reopened,
    assignments(id, [tag]),
  ]);
  const openLoadedDialog = async (allAssigned = false) => {
    const options = page.waitForResponse((response) => {
      const url = new URL(response.url());
      return (
        url.pathname === `/recipe/${id}/tags/options` &&
        !url.searchParams.get("q") &&
        response.request().method() === "GET"
      );
    });
    const dialog = await openTagDialog(page);
    expect((await options).status()).toBe(200);
    if (allAssigned) {
      await expect(
        dialog
          .locator("#recipe-tag-options")
          .getByText("Keine passenden Tags gefunden."),
      ).toBeVisible();
    } else {
      await expectTagQuery(dialog, "");
    }
    return dialog;
  };
  const dialog = await openLoadedDialog();
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  await search.fill("Frisch");
  await expectTagQuery(dialog, "Frisch");
  await expect(tagOptions(dialog)).toHaveCount(1);
  const refresh = () =>
    page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname === `/recipe/${id}/tags` &&
        response.request().method() === "GET" &&
        !new URL(response.url()).searchParams.has("edit"),
    );
  const escaped = refresh();
  await dialog.getByRole("button", { name: "Schließen" }).press("Escape");
  await expect(dialog).toBeHidden();
  expect((await escaped).status()).toBe(200);
  await expect(page.locator("#recipe-tags [data-recipe-tag]")).toHaveText(
    tag.name,
  );
  await openLoadedDialog(true);
  await expect(search).toHaveValue("");
  await expect(
    dialog.getByRole("button", { name: `${tag.name} entfernen` }),
  ).toBeVisible();
  const beforeClose = await page.locator("#recipe-tags").elementHandle();
  const closed = refresh();
  await dialog.getByRole("button", { name: "Schließen" }).click();
  await expect(dialog).toBeHidden();
  expect((await closed).status()).toBe(200);
  await expect
    .poll(() => beforeClose.evaluate((element) => element.isConnected))
    .toBe(false);
  await openLoadedDialog(true);
  const dismissed = refresh();
  await page.mouse.click(1, 1);
  await expect(dialog).toBeHidden();
  expect((await dismissed).status()).toBe(200);
});
